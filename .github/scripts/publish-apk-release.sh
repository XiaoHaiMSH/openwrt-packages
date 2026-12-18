#!/usr/bin/env bash
# 把一次构建的产物合并进固定的 Release：
#   - 只替换这次重新编译的包，其余包沿用 Release 里已有的 apk；
#   - 对“全部 apk”重新生成（可选签名的）packages.adb 索引；
#   - 先传 apk，再传清单，最后才更新索引，下载方任何时刻看到的都是一致的；
#   - 最后清理不再需要的旧版本 apk。
#
# 环境变量：
#   GH_TOKEN GITHUB_REPOSITORY   gh 所需（必填）
#   RELEASE_TAG RELEASE_TITLE    Release 标签与标题（必填）
#   SOURCE_SHA                   本次构建的提交（必填），用来计算各目录的 tree 哈希
#   APK_BIN                      SDK 里的 apk 工具（必填）
#   ARTIFACT_DIR                 build 产物目录；不存在则表示只做清理（可选）
#   APK_PRIVATE_KEY              签名私钥（可选）；未设置则生成未签名索引
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci-common.sh
source "$SCRIPT_DIR/ci-common.sh"

: "${GH_TOKEN:?GH_TOKEN is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${RELEASE_TAG:?RELEASE_TAG is required}"
: "${RELEASE_TITLE:?RELEASE_TITLE is required}"
: "${SOURCE_SHA:?SOURCE_SHA is required}"
: "${APK_BIN:?APK_BIN is required}"
ARTIFACT_DIR="${ARTIFACT_DIR:-}"
APK_PRIVATE_KEY="${APK_PRIVATE_KEY:-}"
SUMMARY_FILE="${GITHUB_STEP_SUMMARY:-/dev/null}"

[[ -x $APK_BIN ]] || ci_die "找不到 apk 工具: $APK_BIN"

work="${WORK_DIR:-${RUNNER_TEMP:-/tmp}/publish-$RELEASE_TAG}"
rm -rf "$work"
mkdir -p "$work"/{old,new,index}
umask 077
key_dir="$(mktemp -d)"
trap 'rm -rf -- "$key_dir"' EXIT
umask 022

FIXED_FILES=(APK-MANIFEST.tsv PACKAGE-STATE.tsv SHA256SUMS packages.adb public-key.pem)

# ------------------------------------------------ 1. 读取 Release 当前状态
# 区分“Release 不存在”(404) 和“读取出错”：后者必须中止，否则会把旧包误清理掉。
release_exists=false
if err="$(gh api "repos/$GITHUB_REPOSITORY/releases/tags/$RELEASE_TAG" 2>&1 > /dev/null)"; then
	release_exists=true
elif grep -q 'HTTP 404' <<< "$err"; then
	release_exists=false
else
	ci_die "读取 Release $RELEASE_TAG 失败: $err"
fi

touch "$work/old/PACKAGE-STATE.tsv" "$work/old/APK-MANIFEST.tsv"
if [[ $release_exists == true ]]; then
	assets="$(ci_release_assets "$RELEASE_TAG")"
	if awk -F'\t' '$2 == "APK-MANIFEST.tsv" { found = 1 } END { exit !found }' <<< "$assets"; then
		gh release download "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
			--pattern PACKAGE-STATE.tsv --pattern APK-MANIFEST.tsv \
			--dir "$work/old" --clobber || ci_die "下载 Release 里的清单失败"
	else
		ci_warn "Release 里还没有 APK-MANIFEST.tsv（首次迁移），将按全新状态发布"
	fi
fi

# ------------------------------------------------ 2. 合并清单与状态
ci_discover_packages > "$work/present.txt"

: > "$work/new/APK-MANIFEST.tsv"
if [[ -n $ARTIFACT_DIR && -f $ARTIFACT_DIR/APK-MANIFEST.tsv ]]; then
	cp -p "$ARTIFACT_DIR"/*.apk "$work/new/" 2> /dev/null || true
	cp -p "$ARTIFACT_DIR/APK-MANIFEST.tsv" "$work/new/APK-MANIFEST.tsv"
fi
cut -f1 "$work/new/APK-MANIFEST.tsv" | LC_ALL=C sort -u > "$work/rebuilt.txt"

# 新清单里每个文件都必须真实存在且校验和一致。
while IFS=$'\t' read -r dir file name version sum; do
	[[ -n $dir ]] || continue
	[[ -f "$work/new/$file" ]] || ci_die "产物里缺少 $file"
	[[ "$(sha256sum "$work/new/$file" | cut -d' ' -f1)" == "$sum" ]] || ci_die "$file 校验和与清单不一致"
done < "$work/new/APK-MANIFEST.tsv"

merge_rows() { # <old-file> <new-file> -> 保留仍存在且未重编的旧行，再追加新行
	awk -F'\t' '
		FILENAME == ARGV[1] { present[$1] = 1; next }
		FILENAME == ARGV[2] { rebuilt[$1] = 1; next }
		($1 in present) && !($1 in rebuilt)' \
		"$work/present.txt" "$work/rebuilt.txt" "$1"
	cat "$2"
}

merge_rows "$work/old/APK-MANIFEST.tsv" "$work/new/APK-MANIFEST.tsv" > "$work/manifest.tsv"

: > "$work/new/PACKAGE-STATE.tsv"
while IFS= read -r dir; do
	[[ -n $dir ]] || continue
	printf '%s\t%s\n' "$dir" "$(ci_tree_hash "$dir" "$SOURCE_SHA")" >> "$work/new/PACKAGE-STATE.tsv"
done < "$work/rebuilt.txt"
merge_rows "$work/old/PACKAGE-STATE.tsv" "$work/new/PACKAGE-STATE.tsv" > "$work/state.tsv"

# ------------------------------------------------ 3. 取回沿用的旧 apk 并校验
: > "$work/drop.txt"
while IFS=$'\t' read -r dir file name version sum; do
	[[ -n $dir ]] || continue
	if [[ -f "$work/new/$file" ]]; then
		cp -p "$work/new/$file" "$work/index/$file"
		continue
	fi
	if gh release download "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --pattern "$file" --dir "$work/index" --clobber > /dev/null 2>&1 &&
		[[ "$(sha256sum "$work/index/$file" | cut -d' ' -f1)" == "$sum" ]]; then
		continue
	fi
	ci_warn "$dir 沿用的 $file 在 Release 里缺失或已损坏，丢弃该目录，下次构建会重新编译"
	rm -f "$work/index/$file"
	printf '%s\n' "$dir" >> "$work/drop.txt"
done < "$work/manifest.tsv"

if [[ -s $work/drop.txt ]]; then
	sort -u "$work/drop.txt" -o "$work/drop.txt"
	for f in manifest state; do
		awk -F'\t' 'FILENAME == ARGV[1] { drop[$1] = 1; next } !($1 in drop)' "$work/drop.txt" "$work/$f.tsv" > "$work/$f.tsv.tmp"
		mv "$work/$f.tsv.tmp" "$work/$f.tsv"
	done
fi

# 索引只包含清单里仍然有效的 apk。
cut -f2 "$work/manifest.tsv" | LC_ALL=C sort -u > "$work/valid-files.txt"
for f in "$work"/index/*.apk; do
	[[ -e $f ]] || continue
	if ! grep -qxF -- "$(basename -- "$f")" "$work/valid-files.txt"; then
		rm -f -- "$f"
	fi
done

# ------------------------------------------------ 4. 生成索引
have_index=false
if compgen -G "$work/index/*.apk" > /dev/null; then
	(
		cd "$work/index"
		if [[ -n $APK_PRIVATE_KEY ]]; then
			echo "检测到 APK_PRIVATE_KEY，生成签名索引"
			printf '%s\n' "$APK_PRIVATE_KEY" > "$key_dir/private-key.pem"
			chmod 600 "$key_dir/private-key.pem"
			"$APK_BIN" mkndx --allow-untrusted --sign "$key_dir/private-key.pem" --output packages.adb -- *.apk
			openssl ec -in "$key_dir/private-key.pem" -pubout -out public-key.pem
		else
			echo "未设置 APK_PRIVATE_KEY，生成未签名索引"
			"$APK_BIN" mkndx --allow-untrusted --output packages.adb -- *.apk
		fi
	)
	[[ -s $work/index/packages.adb ]] || ci_die "packages.adb 生成失败"
	have_index=true
else
	ci_warn "没有任何 apk，跳过索引生成"
fi

if [[ $have_index == true ]]; then
	(cd "$work/index" && sha256sum -- *.apk packages.adb > SHA256SUMS)
else
	: > "$work/index/SHA256SUMS"
fi
cp "$work/manifest.tsv" "$work/index/APK-MANIFEST.tsv"
cp "$work/state.tsv" "$work/index/PACKAGE-STATE.tsv"

# ------------------------------------------------ 5. 发布说明
notes="$work/release_notes.md"
{
	echo "自动构建：仅重新编译有变化的软件包，其余沿用上一次的构建结果。"
	echo
	echo "- 更新时间：$(date -u '+%Y-%m-%d %H:%M UTC')"
	echo "- 源码提交：\`${SOURCE_SHA:0:7}\`"
	echo
	echo "## 📦 最新发布"
	echo
	echo "| 软件包名称 | 软件包版本 |"
	echo "| --- | --- |"
	awk -F'\t' '$3 !~ /^luci-i18n-/ { printf "| %s | %s |\n", $3, $4 }' "$work/manifest.tsv" | LC_ALL=C sort -u
} > "$notes"

# ------------------------------------------------ 6. 上传（apk → 清单 → 索引）
if [[ $release_exists == false ]]; then
	gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
		--target "$SOURCE_SHA" --title "$RELEASE_TITLE" --notes-file "$notes"
fi

new_apks=()
while IFS= read -r f; do
	if [[ -n $f && -f "$work/new/$f" && -f "$work/index/$f" ]]; then
		new_apks+=("$work/new/$f")
	fi
done < <(cut -f2 "$work/new/APK-MANIFEST.tsv")
if ((${#new_apks[@]} > 0)); then
	"$SCRIPT_DIR/upload-release-assets.sh" "$RELEASE_TAG" "${new_apks[@]}"
fi

meta=()
for f in APK-MANIFEST.tsv PACKAGE-STATE.tsv SHA256SUMS; do
	if [[ -s $work/index/$f ]]; then meta+=("$work/index/$f"); fi
done
if ((${#meta[@]} > 0)); then
	"$SCRIPT_DIR/upload-release-assets.sh" "$RELEASE_TAG" "${meta[@]}"
fi

if [[ $have_index == true ]]; then
	last=("$work/index/packages.adb")
	[[ ! -s $work/index/public-key.pem ]] || last+=("$work/index/public-key.pem")
	"$SCRIPT_DIR/upload-release-assets.sh" "$RELEASE_TAG" "${last[@]}"
fi

gh release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --title "$RELEASE_TITLE" --notes-file "$notes"

# ------------------------------------------------ 7. 清理不再需要的资产
{
	cut -f2 "$work/manifest.tsv"
	for f in "${FIXED_FILES[@]}"; do
		if [[ -s $work/index/$f ]]; then printf '%s\n' "$f"; fi
	done
} | LC_ALL=C sort -u > "$work/keep.txt"

removed_count=0
while IFS=$'\t' read -r asset_id asset_name _; do
	[[ -n $asset_id ]] || continue
	if ! grep -qxF -- "$asset_name" "$work/keep.txt"; then
		echo "删除旧资产: $asset_name"
		gh api -X DELETE "repos/$GITHUB_REPOSITORY/releases/assets/$asset_id" > /dev/null
		removed_count=$((removed_count + 1))
	fi
done < <(ci_release_assets "$RELEASE_TAG")

{
	echo "### 发布结果 ($RELEASE_TAG)"
	echo
	echo "- 本次更新目录: $(paste -sd, "$work/rebuilt.txt" | sed 's/^$/无/')"
	echo "- Release 内 apk 总数: $(wc -l < "$work/manifest.tsv")"
	echo "- 清理旧资产: $removed_count 个"
	if [[ -s $work/drop.txt ]]; then
		echo "- 已丢弃(下次重编): $(paste -sd, "$work/drop.txt")"
	fi
} >> "$SUMMARY_FILE"
