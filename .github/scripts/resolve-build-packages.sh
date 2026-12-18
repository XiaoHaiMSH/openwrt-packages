#!/usr/bin/env bash
# 判断每个平台需要重新编译哪些软件包，输出 GitHub Actions 矩阵。
#
# 判断依据：Release 里的 PACKAGE-STATE.tsv（目录 → 上次成功发布时的 git tree 哈希）。
# 目录内容和上次不同、或 Release 里没有它的 apk，就需要重编。
#
# 环境变量：
#   PLATFORMS            平台定义 JSON 数组（必填）
#   GITHUB_REPOSITORY    owner/repo（必填）
#   REQUESTED_PACKAGES   手动指定要编译的包目录（逗号/空格/换行分隔），非空则只编译这些
#   REBUILD_ALL          true 则全部重编
#   EVENT_NAME           触发事件；schedule 且当天是 FULL_REBUILD_WEEKDAY 时全部重编
#   FULL_REBUILD_WEEKDAY 每周全量重编的星期（1=周一 … 7=周日，UTC），默认 7
#   SOURCE_REF           用来取 tree 哈希的提交，默认 HEAD
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci-common.sh
source "$SCRIPT_DIR/ci-common.sh"

: "${PLATFORMS:?PLATFORMS is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
EVENT_NAME="${EVENT_NAME:-}"
REQUESTED_PACKAGES="${REQUESTED_PACKAGES:-}"
REBUILD_ALL="${REBUILD_ALL:-false}"
FULL_REBUILD_WEEKDAY="${FULL_REBUILD_WEEKDAY:-7}"
SOURCE_REF="${SOURCE_REF:-HEAD}"
OUTPUT_FILE="${GITHUB_OUTPUT:-/dev/stdout}"
SUMMARY_FILE="${GITHUB_STEP_SUMMARY:-/dev/null}"

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

mapfile -t all_dirs < <(ci_discover_packages)
((${#all_dirs[@]} > 0)) || ci_die "仓库里没有找到任何软件包目录"

declare -A tree=()
for dir in "${all_dirs[@]}"; do
	tree[$dir]="$(ci_tree_hash "$dir" "$SOURCE_REF")" || ci_die "读取 $dir 的 git tree 失败"
done

mapfile -t requested < <(printf '%s\n' "$REQUESTED_PACKAGES" | ci_split_list)

mode=auto
if ((${#requested[@]} > 0)); then
	for dir in "${requested[@]}"; do
		[[ -n ${tree[$dir]:-} ]] || ci_die "指定的软件包不存在: $dir"
	done
	mode=manual
elif [[ $REBUILD_ALL == true ]]; then
	mode=all
elif [[ $EVENT_NAME == schedule && "$(date -u +%u)" == "$FULL_REBUILD_WEEKDAY" ]]; then
	mode=all
fi

printf '%s\t%s\n' mode "$mode" > "$tmp/mode"
: > "$tmp/plan.tsv"

while IFS=$'\t' read -r platform release_tag; do
	[[ -n $platform ]] || continue
	state_dir="$tmp/$platform"
	mkdir -p "$state_dir"

	# 读不到状态（首次运行、Release 不存在）就当作全部需要编译，方向是安全的。
	gh release download "$release_tag" --repo "$GITHUB_REPOSITORY" \
		--pattern PACKAGE-STATE.tsv --pattern APK-MANIFEST.tsv \
		--dir "$state_dir" --clobber > /dev/null 2>&1 || true
	touch "$state_dir/PACKAGE-STATE.tsv" "$state_dir/APK-MANIFEST.tsv"

	changed=()
	case "$mode" in
		manual) changed=("${requested[@]}") ;;
		all) changed=("${all_dirs[@]}") ;;
		*)
			for dir in "${all_dirs[@]}"; do
				old_hash="$(awk -F'\t' -v d="$dir" '$1 == d { print $2; exit }' "$state_dir/PACKAGE-STATE.tsv")"
				rows="$(awk -F'\t' -v d="$dir" '$1 == d { n++ } END { print n + 0 }' "$state_dir/APK-MANIFEST.tsv")"
				if [[ $old_hash != "${tree[$dir]}" || $rows -eq 0 ]]; then
					changed+=("$dir")
				fi
			done
			;;
	esac

	removed=()
	while IFS= read -r dir; do
		[[ -n $dir ]] || continue
		if [[ -z ${tree[$dir]:-} ]]; then
			removed+=("$dir")
		fi
	done < <(cut -f1 "$state_dir/PACKAGE-STATE.tsv" "$state_dir/APK-MANIFEST.tsv" | LC_ALL=C sort -u)

	pkg_hash=""
	if ((${#changed[@]} > 0)); then
		pkg_hash="$(for dir in "${changed[@]}"; do printf '%s %s\n' "$dir" "${tree[$dir]}"; done | sha256sum | cut -c1-16)"
	fi

	printf '%s\t%s\t%s\t%s\n' "$platform" "$(ci_join "${changed[@]}")" "$(ci_join "${removed[@]}")" "$pkg_hash" >> "$tmp/plan.tsv"
done < <(python3 -c '
import json, os
for p in json.loads(os.environ["PLATFORMS"]):
    print(p["platform"], p["release_tag"], sep="\t")
')

PLAN_FILE="$tmp/plan.tsv" python3 - "$OUTPUT_FILE" "$SUMMARY_FILE" "$mode" <<'PY'
import json, os, sys

out_file, summary_file, mode = sys.argv[1:4]
platforms = {p["platform"]: p for p in json.loads(os.environ["PLATFORMS"])}
include, lines = [], [f"### 构建计划（模式：{mode}）", ""]

with open(os.environ["PLAN_FILE"], encoding="utf-8") as fh:
    for row in fh:
        platform, packages, removed, pkg_hash = (row.rstrip("\n").split("\t") + ["", "", "", ""])[:4]
        if not platform:
            continue
        if packages or removed:
            entry = dict(platforms[platform])
            entry.update(packages=packages, removed=removed, packages_hash=pkg_hash)
            include.append(entry)
        lines.append(
            f"- {platform}: 编译 `{packages or '无'}`；移除 `{removed or '无'}`"
        )

matrix = json.dumps({"include": include}, ensure_ascii=False, separators=(",", ":"))
with open(out_file, "a", encoding="utf-8") as fh:
    fh.write(f"matrix={matrix}\n")
    fh.write(f"has_work={'true' if include else 'false'}\n")
with open(summary_file, "a", encoding="utf-8") as fh:
    fh.write("\n".join(lines) + "\n")
print("\n".join(lines), file=sys.stderr)
PY
