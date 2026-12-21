#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYNC_TARGET="${SYNC_TARGET:-all}"

# 上游仓库配置（按需增删）：
# 名称|仓库地址|分支|包目录列表（空格分隔，可带 @date 或 @版本）
UPSTREAMS=(
	"adguardhome|https://github.com/stevenjoezhang/luci-app-adguardhome|dev|luci-app-adguardhome=.@date"
	"docker|https://github.com/XiaoHaiSly/luci-app-dockerman|main|luci-app-dockerman docker-compose docker dockerd containerd runc tini"
	"homeproxy|https://github.com/XiaoHaiMSH/luci-app-homeproxy|main|luci-app-homeproxy hiddify-core"
	"lucky|https://github.com/gdy666/luci-app-lucky|main|luci-app-lucky@date lucky"
	"mosdns|https://github.com/sbwml/luci-app-mosdns|v5|luci-app-mosdns@date mosdns geo2txt"
	"openlist2|https://github.com/sbwml/luci-app-openlist2|main|luci-app-openlist2@date openlist2"
)

failed=()
changed_packages=()

for entry in "${UPSTREAMS[@]}"; do
	IFS='|' read -r name url branch packages <<< "$entry"
	[[ "$SYNC_TARGET" == "all" || "$SYNC_TARGET" == "$name" ]] || continue
	[[ -n "$packages" ]] || continue

	upstream="$url"
	[[ -z "$branch" ]] || upstream="$url $branch"
	echo "== 同步 ${name}：${url}${branch:+（分支 ${branch}）} =="

	git reset --hard -q HEAD || true

	output_file="$(mktemp)"
	: > "$output_file"
	if UPSTREAM="$upstream" PACKAGES="$packages" GITHUB_OUTPUT="$output_file" \
		bash "$SCRIPT_DIR/sync-pkg.sh"; then
		changed="$(sed -n 's/^changed=//p' "$output_file" | tail -n1)"
		packages_out="$(sed -n 's/^packages=//p' "$output_file" | tail -n1)"
		if [[ "$changed" == true && -n "$packages_out" ]]; then
			changed_packages+=("$packages_out")
		fi
	else
		failed+=("$name")
		echo "::warning::同步 ${name} 失败，继续处理其他上游"
	fi
	rm -f "$output_file"
done

packages_csv=''
for item in "${changed_packages[@]}"; do
	packages_csv="${packages_csv:+$packages_csv,}$item"
done
if [[ -n "$packages_csv" ]]; then
	packages_csv="$(printf '%s\n' "$packages_csv" | tr ',' '\n' | sed '/^[[:space:]]*$/d' | sort -u | paste -sd, -)"
fi

build_result='本次没有软件包变更，不触发编译。'
if [[ -n "$packages_csv" ]]; then
	gh workflow run Build-APK-Packages.yml \
		--repo "$GITHUB_REPOSITORY" \
		--ref "${GITHUB_REF_NAME:-main}" \
		-f "packages=$packages_csv"
	build_result="已触发编译：$packages_csv"
fi
echo "$build_result"

failed_csv=''
if (( ${#failed[@]} > 0 )); then
	failed_csv="$(printf '%s\n' "${failed[@]}" | paste -sd, -)"
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
	{
		printf '### 同步结果\n\n'
		printf -- '- 变更软件包：%s\n' "${packages_csv:-无}"
		printf -- '- 编译：%s\n' "$build_result"
		printf -- '- 失败阶段：%s\n' "${failed_csv:-无}"
	} >> "$GITHUB_STEP_SUMMARY"
fi

if [[ -n "$failed_csv" ]]; then
	printf '以下同步阶段失败：%s\n' "$failed_csv" >&2
	exit 1
fi
