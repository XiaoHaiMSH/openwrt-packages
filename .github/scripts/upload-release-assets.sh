#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci-common.sh
source "$SCRIPT_DIR/ci-common.sh"

(($# >= 2)) || {
	printf 'Usage: %s <tag> <file>...\n' "$0" >&2
	exit 2
}
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
tag="$1"
shift
MAX_ATTEMPTS="${MAX_ATTEMPTS:-4}"

pending_files() {
	local assets file name size sum remote_size remote_digest
	assets="$(ci_release_assets "$tag")"
	for file in "$@"; do
		name="$(basename -- "$file")"
		size="$(stat -c %s -- "$file")"
		sum="sha256:$(sha256sum -- "$file" | cut -d' ' -f1)"
		IFS=$'\t' read -r remote_size remote_digest < <(
			awk -F'\t' -v n="$name" '$2 == n { print $3 "\t" $4; exit }' <<< "$assets"
		) || true
		if [[ -n ${remote_digest:-} ]]; then
			[[ $remote_digest == "$sum" ]] || printf '%s\n' "$file"
		elif [[ ${remote_size:-} != "$size" ]]; then
			printf '%s\n' "$file"
		fi
		remote_size="" remote_digest=""
	done
}

for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
	mapfile -t todo < <(pending_files "$@")
	if ((${#todo[@]} == 0)); then
		echo "所有资产已就绪（第 $attempt 轮检查）"
		exit 0
	fi
	printf '第 %d 轮：上传 %d 个文件\n' "$attempt" "${#todo[@]}"
	gh release upload "$tag" --repo "$GITHUB_REPOSITORY" --clobber -- "${todo[@]}" || ci_warn "上传出错，稍后重试"
	sleep $((attempt * 3))
done

mapfile -t todo < <(pending_files "$@")
((${#todo[@]} == 0)) || ci_die "以下文件上传后校验失败: ${todo[*]}"
