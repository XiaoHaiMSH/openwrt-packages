#!/usr/bin/env bash
# 公共函数，由其他脚本 source 引用，不要直接执行。

CI_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CI_REPO_ROOT="${CI_REPO_ROOT:-${REPO_ROOT:-$(cd -- "$CI_SCRIPT_DIR/../.." && pwd)}}"

ci_log() { printf '%s\n' "$*" >&2; }
ci_warn() { printf '::warning::%s\n' "$*" >&2; }
ci_die() {
	printf '::error::%s\n' "$*" >&2
	exit 1
}

# 把逗号 / 空格 / 换行分隔的列表（stdin）拆成一行一个。
ci_split_list() {
	tr ', \t\r' '\n\n\n\n' | awk 'NF'
}

ci_join() {
	local IFS=,
	printf '%s' "$*"
}

# 仓库根目录下所有带 Makefile 的一级目录，即“软件包目录”。
ci_discover_packages() {
	find "$CI_REPO_ROOT" -mindepth 2 -maxdepth 2 -type f -name Makefile \
		-printf '%h\n' |
		sed "s#^$CI_REPO_ROOT/##" |
		awk -F / '$1 !~ /^\./' |
		LC_ALL=C sort -u
}

# 读取 Makefile 里第一处 VAR:=value（不展开变量）。
ci_makefile_var() {
	awk -v var="$2" '
		$0 ~ "^" var "[[:space:]]*:?=" {
			sub("^" var "[[:space:]]*:?=[[:space:]]*", "")
			sub("[[:space:]]*#.*$", "")
			sub("[[:space:]]+$", "")
			print
			exit
		}' "$CI_REPO_ROOT/$1/Makefile"
}

# 一个目录最终会产出哪些 apk 包名（不含 i18n）。
# 优先级：目录内 APK-PACKAGES 清单 > luci.mk（PKG_NAME 或目录名）
#       > Makefile 里的 define Package/<name> > PKG_NAME > 目录名。
# 注意：docker-compose 目录的 PKG_NAME 是 compose，但产出的包叫 docker-compose，
# 所以必须看 define Package，不能只看 PKG_NAME。
ci_package_names() {
	local dir=$1
	local makefile="$CI_REPO_ROOT/$dir/Makefile"
	local manifest="$CI_REPO_ROOT/$dir/APK-PACKAGES"
	local names pkg

	if [[ -f $manifest ]]; then
		awk '{ sub(/#.*/, "") } NF { print $1 }' "$manifest" | awk '!seen[$0]++'
		return 0
	fi

	if grep -Eq 'luci\.mk' "$makefile"; then
		pkg="$(ci_makefile_var "$dir" PKG_NAME)"
		printf '%s\n' "${pkg:-$dir}"
		return 0
	fi

	names="$(sed -n 's#^define Package/\([A-Za-z0-9._+-]\{1,\}\)[[:space:]]*$#\1#p' "$makefile" | awk '!seen[$0]++')"
	if [[ -n $names ]]; then
		printf '%s\n' "$names"
		return 0
	fi

	pkg="$(ci_makefile_var "$dir" PKG_NAME)"
	printf '%s\n' "${pkg:-$dir}"
}

# luci-app-* 且带中文翻译（po/zh_Hans 或 po/zh-cn）时，额外产出 luci-i18n-*-zh-cn。
ci_i18n_names() {
	local dir=$1 name
	if [[ ! -d "$CI_REPO_ROOT/$dir/po/zh_Hans" && ! -d "$CI_REPO_ROOT/$dir/po/zh-cn" ]]; then
		return 0
	fi
	while IFS= read -r name; do
		if [[ $name == luci-app-* ]]; then
			printf 'luci-i18n-%s-zh-cn\n' "${name#luci-app-}"
		fi
	done < <(ci_package_names "$dir")
}

# 目录 + 提交 → git tree 哈希；目录内容不变则哈希不变，用来判断“有没有变化”。
ci_tree_hash() {
	git -C "$CI_REPO_ROOT" rev-parse --verify --quiet "$2:$1"
}

# 列出 Release 资产：id<TAB>name<TAB>size<TAB>digest
ci_release_assets() {
	gh api --paginate "repos/$GITHUB_REPOSITORY/releases/tags/$1" \
		--jq '.assets[] | [.id, .name, .size, (.digest // "")] | @tsv'
}
