#!/usr/bin/env bash
# 在 ImmortalWrt SDK 里编译指定的软件包，并把 apk 收集到输出目录。
#
# 环境变量：
#   SDK_ROOT     SDK 根目录（必填）
#   OUTPUT_DIR   输出目录（必填）：*.apk、APK-MANIFEST.tsv、SHA256SUMS、FAILED.tsv
#   PACKAGES     要编译的包目录，逗号/空格分隔（必填）
#   TARGET / SUBTARGET   例如 qualcommax / ipq60xx（必填）
#
# 单个包失败不会中断其他包：失败项写入 FAILED.tsv，脚本最后以退出码 3 结束。
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci-common.sh
source "$SCRIPT_DIR/ci-common.sh"

: "${SDK_ROOT:?SDK_ROOT is required}"
: "${OUTPUT_DIR:?OUTPUT_DIR is required}"
: "${PACKAGES:?PACKAGES is required}"
: "${TARGET:?TARGET is required}"
: "${SUBTARGET:?SUBTARGET is required}"
JOBS="${JOBS:-$(nproc)}"
APK_BIN="$SDK_ROOT/staging_dir/host/bin/apk"
FAILED_FILE="$OUTPUT_DIR/FAILED.tsv"
MANIFEST_FILE="$OUTPUT_DIR/APK-MANIFEST.tsv"

[[ -x $APK_BIN ]] || ci_die "SDK 里找不到 apk 工具: $APK_BIN"

mapfile -t selected < <(printf '%s\n' "$PACKAGES" | ci_split_list)
mapfile -t all_dirs < <(ci_discover_packages)
declare -A known=()
for dir in "${all_dirs[@]}"; do known[$dir]=1; done
for dir in "${selected[@]}"; do
	[[ -n ${known[$dir]:-} ]] || ci_die "仓库里没有软件包目录: $dir"
done

rm -rf "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"
: > "$FAILED_FILE"
: > "$MANIFEST_FILE"

declare -A failed=()
mark_failed() {
	failed[$1]=1
	printf '%s\t%s\n' "$1" "$2" >> "$FAILED_FILE"
	printf '::error::%s: %s\n' "$1" "$2" >&2
}

# 某个目录应当产出的全部包名（含 i18n）。
expected_names() {
	ci_package_names "$1"
	ci_i18n_names "$1"
}

# ---------------------------------------------------------------- feeds
echo "::group::更新并安装 feeds"
"$SDK_ROOT/scripts/feeds" update -a
"$SDK_ROOT/scripts/feeds" install -a
echo "::endgroup::"

# ----------------------------------------------------- 放进 package/ 目录
# 全部本仓库的包都放进去（本仓库的包之间有依赖，例如 luci-app-dockerman → docker），
# 再删掉 package/feeds 里同名的软链接，让本仓库的版本覆盖官方版本。
# 不改动 feeds/ 本身，保持它是干净的。
echo "::group::安装本仓库软件包到 package/"
for dir in "${all_dirs[@]}"; do
	rm -rf "${SDK_ROOT:?}/package/$dir"
	cp -a "$CI_REPO_ROOT/$dir" "$SDK_ROOT/package/$dir"

	while IFS= read -r candidate; do
		[[ -n $candidate ]] || continue
		{ find "$SDK_ROOT/package/feeds" -mindepth 2 -maxdepth 2 -type l -name "$candidate" -print -delete 2> /dev/null || true; } |
			sed "s#^#覆盖官方包: #"
	done < <({
		printf '%s\n' "$dir"
		ci_package_names "$dir"
	} | awk '!seen[$0]++')
done
echo "::endgroup::"

# ---------------------------------------------------------------- .config
echo "::group::生成 .config"
BUILD_ZH_HANS=false
for dir in "${selected[@]}"; do
	if [[ -d "$CI_REPO_ROOT/$dir/po/zh_Hans" || -d "$CI_REPO_ROOT/$dir/po/zh-cn" ]]; then
		BUILD_ZH_HANS=true
	fi
done

{
	echo "CONFIG_TARGET_${TARGET}=y"
	echo "CONFIG_TARGET_${TARGET}_${SUBTARGET}=y"
	echo "CONFIG_TARGET_MULTI_PROFILE=y"
	echo "CONFIG_DEVEL=y"
	echo "CONFIG_BUILD_LOG=y"
	if [[ $BUILD_ZH_HANS == true ]]; then
		echo "CONFIG_LUCI_LANG_zh_Hans=m"
	fi
	for dir in "${selected[@]}"; do
		while IFS= read -r name; do
			if [[ -n $name ]]; then echo "CONFIG_PACKAGE_${name}=m"; fi
		done < <(expected_names "$dir")
	done
} > "$SDK_ROOT/.config"
make -C "$SDK_ROOT" defconfig

# defconfig 会悄悄丢掉依赖不满足 / 不存在的包，这里提前发现并报错。
for dir in "${selected[@]}"; do
	while IFS= read -r name; do
		[[ -n $name ]] || continue
		grep -qx "CONFIG_PACKAGE_${name}=m" "$SDK_ROOT/.config" ||
			mark_failed "$dir" "defconfig 之后 $name 没有被启用（依赖不满足或包名不对）"
	done < <(expected_names "$dir")
done
echo "::endgroup::"

# ---------------------------------------------------------------- 编译
for dir in "${selected[@]}"; do
	[[ -z ${failed[$dir]:-} ]] || continue
	echo "::group::编译 $dir"

	# 清掉旧的源码缓存，避免 PKG_HASH:=skip 的包用到过期源码。
	while IFS= read -r prefix; do
		[[ -n $prefix ]] || continue
		find -H "$SDK_ROOT/dl" -maxdepth 1 -type f \( -name "$prefix-*" -o -name "$prefix.*" \) -print -delete 2> /dev/null || true
	done < <({
		printf '%s\n' "$dir"
		expected_names "$dir"
		ci_makefile_var "$dir" PKG_NAME
	} | awk 'NF && !seen[$0]++')

	make -C "$SDK_ROOT" "package/$dir/clean" > /dev/null 2>&1 || true

	if ! make -C "$SDK_ROOT" -j"$JOBS" "package/$dir/compile"; then
		echo "并行编译失败，改用 -j1 V=s 重试以便看到完整日志"
		make -C "$SDK_ROOT" -j1 V=s "package/$dir/compile" || mark_failed "$dir" "编译失败"
	fi
	echo "::endgroup::"
done

# ---------------------------------------------------------------- 收集
echo "::group::收集 apk"
index_file="$(mktemp)"
trap 'rm -f -- "$index_file"' EXIT
while IFS= read -r -d '' apk; do
	"$APK_BIN" adbdump "$apk" | awk -v f="$apk" '
		!n && /^  name: /    { sub(/^  name: /, "");    n = $0 }
		!v && /^  version: / { sub(/^  version: /, ""); v = $0 }
		END { printf "%s\t%s\t%s\n", n, v, f }'
done < <(find "$SDK_ROOT/bin" -type f -name '*.apk' -print0) > "$index_file"

for dir in "${selected[@]}"; do
	[[ -z ${failed[$dir]:-} ]] || continue

	rows=()
	ok=true
	while IFS= read -r name; do
		[[ -n $name ]] || continue
		mapfile -t hits < <(awk -F'\t' -v n="$name" '$1 == n' "$index_file")
		if ((${#hits[@]} == 0)); then
			mark_failed "$dir" "没有找到产物 $name"
			ok=false
			break
		elif ((${#hits[@]} > 1)); then
			mark_failed "$dir" "找到多个 $name 产物，无法确定用哪个"
			ok=false
			break
		fi
		IFS=$'\t' read -r _ version file <<< "${hits[0]}"
		rows+=("$name"$'\t'"$version"$'\t'"$file")
	done < <(expected_names "$dir")
	[[ $ok == true ]] || continue

	for row in "${rows[@]}"; do
		IFS=$'\t' read -r name version file <<< "$row"
		cp -p "$file" "$OUTPUT_DIR/"
		sum="$(sha256sum "$file" | cut -d' ' -f1)"
		printf '%s\t%s\t%s\t%s\t%s\n' "$dir" "$(basename -- "$file")" "$name" "$version" "$sum" >> "$MANIFEST_FILE"
	done
done

if compgen -G "$OUTPUT_DIR/*.apk" > /dev/null; then
	(cd "$OUTPUT_DIR" && sha256sum -- *.apk > SHA256SUMS)
fi
ls -l "$OUTPUT_DIR"
echo "::endgroup::"

{
	echo "### 编译结果 (${TARGET}/${SUBTARGET})"
	echo
	echo "- 成功: $(cut -f1 "$MANIFEST_FILE" | sort -u | wc -l) 个目录，$(wc -l < "$MANIFEST_FILE") 个 apk"
	echo "- 失败: $(cut -f1 "$FAILED_FILE" | sort -u | wc -l) 个目录"
	if [[ -s $FAILED_FILE ]]; then
		echo
		awk -F'\t' '{ printf "  - `%s`: %s\n", $1, $2 }' "$FAILED_FILE"
	fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

[[ ! -s $FAILED_FILE ]] || exit 3
