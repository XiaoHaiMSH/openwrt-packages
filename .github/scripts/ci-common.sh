#!/usr/bin/env bash

CI_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CI_REPO_ROOT="${CI_REPO_ROOT:-${REPO_ROOT:-$(cd -- "$CI_SCRIPT_DIR/../.." && pwd)}}"

ci_log() { printf '%s\n' "$*" >&2; }
ci_warn() { printf '::warning::%s\n' "$*" >&2; }
ci_die() {
	printf '::error::%s\n' "$*" >&2
	exit 1
}

ci_split_list() {
	tr ', \t\r' '\n\n\n\n' | awk 'NF'
}

ci_join() {
	local IFS=,
	printf '%s' "$*"
}

ci_discover_packages() {
	find "$CI_REPO_ROOT" -mindepth 2 -maxdepth 2 -type f -name Makefile \
		-printf '%h\n' |
		sed "s#^$CI_REPO_ROOT/##" |
		awk -F / '$1 !~ /^\./' |
		LC_ALL=C sort -u
}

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

# 包名优先级：APK-PACKAGES > luci.mk > define Package > PKG_NAME > 目录名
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

ci_tree_hash() {
	git -C "$CI_REPO_ROOT" rev-parse --verify --quiet "$2:$1"
}

ci_release_assets() {
	gh api --paginate "repos/$GITHUB_REPOSITORY/releases/tags/$1" \
		--jq '.assets[] | [.id, .name, .size, (.digest // "")] | @tsv'
}
