#!/usr/bin/env bash

set -euo pipefail

if (( $# < 6 )); then
	printf 'Usage: %s <output-dir> <release-tag> <platform-name> <architecture> <sdk-target> <source-sha> [packages-display]\n' "$0" >&2
	exit 2
fi

OUTPUT_DIR="$(realpath "$1")"
RELEASE_TAG="$2"
PLATFORM_NAME="$3"
ARCHITECTURE="$4"
SDK_TARGET="$5"
SOURCE_SHA="$6"
PACKAGES_DISPLAY="${7:-}"

: "${GH_TOKEN:?GH_TOKEN is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${APK_TOOL:?APK_TOOL is required}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci-common.sh
source "$SCRIPT_DIR/ci-common.sh"
cd "$CI_REPO_ROOT"

temp_dir="$(mktemp -d)"
trap 'rm -rf -- "$temp_dir"' EXIT

(cd "$OUTPUT_DIR" && sha256sum --check --strict SHA256SUMS)

# 当前仓库里存在的全部软件包名（含中文翻译包）
ci_discover_packages > "$temp_dir/packages"
: > "$temp_dir/current-names"
while IFS= read -r package_dir; do
	ci_package_names "$package_dir" >> "$temp_dir/current-names"
	ci_luci_translation_name "$package_dir" >> "$temp_dir/current-names" 2>/dev/null || true
done < "$temp_dir/packages"
awk 'NF && !seen[$0]++' "$temp_dir/current-names" | sort > "$temp_dir/current-names.sorted"
mv "$temp_dir/current-names.sorted" "$temp_dir/current-names"

# 固定 tag：不存在时创建，存在时原地更新，避免下载链接失效
endpoint="repos/$GITHUB_REPOSITORY/releases/tags/$RELEASE_TAG"
release_id=''
if ! release_id="$(gh api "$endpoint" --jq '.id' 2>"$temp_dir/lookup.err")"; then
	if ! grep -q 'HTTP 404' "$temp_dir/lookup.err"; then
		cat "$temp_dir/lookup.err" >&2
		exit 1
	fi
	gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
		--target "$SOURCE_SHA" \
		--title "OpenWrt 软件包 ($PLATFORM_NAME)" \
		--notes '正在上传并校验软件包。'
	release_id="$(gh api "$endpoint" --jq '.id')"
fi

export RELEASE_TAG RELEASE_ID="$release_id"

gh api --paginate \
	"repos/$GITHUB_REPOSITORY/releases/$release_id/assets?per_page=100" \
	--jq '.[] | [.id, .name] | @tsv' > "$temp_dir/assets.tsv"

bundle="$temp_dir/bundle"
mkdir -p "$bundle"
if awk -F '\t' '$2 ~ /\.apk$/ { found=1 } END { exit !found }' "$temp_dir/assets.tsv"; then
	gh release download "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
		--pattern '*.apk' --dir "$bundle"
fi

find "$OUTPUT_DIR" -maxdepth 1 -type f -name '*.apk' -exec cp -p {} "$bundle/" \;
find "$OUTPUT_DIR" -maxdepth 1 -type f -name '*.apk' -printf '%f\n' | sort > "$temp_dir/new-apks.txt"

: > "$temp_dir/classified.tsv"
while IFS= read -r -d '' apk; do
	filename="$(basename "$apk")"
	metadata="$("$APK_TOOL" adbdump "$apk")"
	name="$(awk '/^  name: / { sub(/^  name: /, ""); print; exit }' <<< "$metadata")"
	version="$(awk '/^  version: / { sub(/^  version: /, ""); print; exit }' <<< "$metadata")"
	[[ -n "$name" && -n "$version" ]] || {
		printf 'Unable to read APK metadata: %s\n' "$apk" >&2
		exit 1
	}
	printf '%s\t%s\t%s\n' "$name" "$version" "$filename" >> "$temp_dir/classified.tsv"
done < <(find "$bundle" -maxdepth 1 -type f -name '*.apk' -print0)

declare -A keep_file=()
declare -A keep_version=()
while IFS=$'\t' read -r name version filename; do
	grep -Fqx "$name" "$temp_dir/current-names" || continue
	if [[ -z "${keep_file[$name]:-}" ]]; then
		keep_file["$name"]="$filename"
		keep_version["$name"]="$version"
		continue
	fi
	comparison="$("$APK_TOOL" version --test "$version" "${keep_version[$name]}")"
	if [[ "$comparison" == '>' ]]; then
		keep_file["$name"]="$filename"
		keep_version["$name"]="$version"
	elif [[ "$comparison" == '=' ]] && grep -Fqx "$filename" "$temp_dir/new-apks.txt"; then
		keep_file["$name"]="$filename"
		keep_version["$name"]="$version"
	fi
done < "$temp_dir/classified.tsv"

declare -A keep_names=()
for name in "${!keep_file[@]}"; do
	keep_names["${keep_file[$name]}"]=1
done

stale_assets=()
while IFS=$'\t' read -r name version filename; do
	[[ -n "$filename" ]] || continue
	[[ -z "${keep_names[$filename]:-}" ]] || continue
	printf '移除旧版本/已下线软件包：%s\n' "$filename"
	rm -f "$bundle/$filename"
	asset_id="$(awk -F '\t' -v f="$filename" '$2 == f { print $1; exit }' "$temp_dir/assets.tsv")"
	if [[ -n "$asset_id" ]]; then
		stale_assets+=("$asset_id"$'\t'"$filename")
	fi
done < "$temp_dir/classified.tsv"

upload_files=()
while IFS= read -r filename; do
	[[ -n "$filename" ]] || continue
	[[ -n "${keep_names[$filename]:-}" ]] || continue
	upload_files+=("$bundle/$filename")
done < "$temp_dir/new-apks.txt"

cd "$bundle"
rm -f packages.adb public-key.pem
find . -maxdepth 1 -type f -name '*.apk' -printf '%f\n' | sort > "$temp_dir/apk-list.txt"
mapfile -t apk_list < "$temp_dir/apk-list.txt"
(( ${#apk_list[@]} > 0 )) || {
	printf '没有可用于生成索引的 APK。\n' >&2
	exit 1
}

signed=false
if [[ -n "${APK_PRIVATE_KEY:-}" ]]; then
	echo '检测到 APK_PRIVATE_KEY，生成签名索引'
	key="$temp_dir/private-key.pem"
	printf '%s\n' "$APK_PRIVATE_KEY" > "$key"
	chmod 600 "$key"
	"$APK_TOOL" mkndx --allow-untrusted --sign "$key" --output packages.adb "${apk_list[@]}"
	openssl ec -in "$key" -pubout -out public-key.pem
	rm -f "$key"
	signed=true
else
	echo '未设置 APK_PRIVATE_KEY，生成未签名索引'
	"$APK_TOOL" mkndx --allow-untrusted --output packages.adb "${apk_list[@]}"
fi

if (( ${#stale_assets[@]} > 0 )); then
	for entry in "${stale_assets[@]}"; do
		IFS=$'\t' read -r asset_id asset_name <<< "$entry"
		printf '删除发布资源：%s\n' "$asset_name"
		gh api --method DELETE \
			"repos/$GITHUB_REPOSITORY/releases/assets/$asset_id"
	done
fi

if [[ "$signed" != true ]]; then
	asset_id="$(awk -F '\t' '$2 == "public-key.pem" { print $1; exit }' "$temp_dir/assets.tsv")"
	if [[ -n "$asset_id" ]]; then
		gh api --method DELETE "repos/$GITHUB_REPOSITORY/releases/assets/$asset_id"
	fi
fi

upload_files+=("$bundle/packages.adb")
if [[ "$signed" == true ]]; then
	upload_files+=("$bundle/public-key.pem")
fi
RELEASE_TAG="$RELEASE_TAG" RELEASE_ID="$release_id" \
	"$SCRIPT_DIR/upload-release-assets.sh" "${upload_files[@]}"

notes_file="$temp_dir/release-notes.md"
{
	printf 'OpenWrt 软件包（%s）\n\n' "$PLATFORM_NAME"
	printf -- '- 平台：%s\n' "$PLATFORM_NAME"
	printf -- '- 架构：%s\n' "$ARCHITECTURE"
	printf -- '- SDK 目标：%s\n' "$SDK_TARGET"
	printf -- '- 本次编译：%s\n' "${PACKAGES_DISPLAY:-未指定}"
	printf -- '- 源提交：%s\n' "$SOURCE_SHA"
	printf -- '- APK 索引：%s\n\n' "$(if [[ "$signed" == true ]]; then echo 'packages.adb（已签名，附 public-key.pem）'; else echo 'packages.adb（未签名）'; fi)"
	printf '## 软件包列表\n\n'
	printf '| 软件包 | 版本 |\n| --- | --- |\n'
	while IFS= read -r name; do
		[[ -n "$name" ]] || continue
		[[ -n "${keep_version[$name]:-}" ]] || continue
		printf '| %s | %s |\n' "$name" "${keep_version[$name]}"
	done < <(printf '%s\n' "${!keep_file[@]}" | sort)
} > "$notes_file"

gh release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
	--title "OpenWrt 软件包 ($PLATFORM_NAME)" \
	--notes-file "$notes_file" --prerelease=false

printf '### 已更新发布：%s\n' "$RELEASE_TAG" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
