#!/usr/bin/env bash
set -euo pipefail

arch="${1:?usage: apply-debian-patches.sh <x86_64|arm64> <short_kernel_version>}"
raw_version="${2:?usage: apply-debian-patches.sh <x86_64|arm64> <short_kernel_version>}"

if [[ ! "$raw_version" =~ ^([0-9]+\.[0-9]+) ]]; then
  echo "ERROR: invalid kernel version: $raw_version" >&2
  exit 1
fi
short_version="${BASH_REMATCH[1]}"

case "$arch" in
  x86_64)
    debian_arch="amd64"
    debian_defconfig="x86-64"
    ;;
  arm64)
    debian_arch="arm64"
    debian_defconfig="arm64"
    ;;
  *)
    echo "ERROR: unsupported arch: $arch" >&2
    exit 1
    ;;
esac

workspace="${GITHUB_WORKSPACE:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
config_dest="${workspace}/${debian_defconfig}.config"
debian_repo_url="${DEBIAN_KERNEL_REPO:-https://salsa.debian.org/kernel-team/linux.git}"
strict="${DEBIAN_STRICT:-0}"

resolve_branch() {
  local refs branch candidate
  local -a main_candidates=()
  local has_latest=0

  refs=$(git ls-remote --heads "$debian_repo_url" \
    "refs/heads/debian/${short_version}/*" \
    "refs/heads/debian/latest" | awk '{print $2}')

  while IFS= read -r ref; do
    [[ -n "$ref" ]] || continue
    branch="${ref#refs/heads/}"
    if [[ "$branch" == "debian/latest" ]]; then
      has_latest=1
      continue
    fi
    case "$branch" in
      *-backports|*-backports-*|*-security|*-pu|*-updates|*-lts)
        continue
        ;;
      "debian/${short_version}/"*)
        main_candidates+=("$branch")
        ;;
    esac
  done <<< "$refs"

  if (( ${#main_candidates[@]} > 0 )); then
    for preferred in "debian/${short_version}/sid" "debian/${short_version}/forky"; do
      for candidate in "${main_candidates[@]}"; do
        if [[ "$candidate" == "$preferred" ]]; then
          printf '%s\n' "$candidate"
          return 0
        fi
      done
    done
    printf '%s\n' "${main_candidates[@]}" | LC_ALL=C sort | tail -n 1
    return 0
  fi

  if (( has_latest == 1 )); then
    printf 'debian/latest\n'
    return 0
  fi

  return 1
}

if ! selected_branch=$(resolve_branch); then
  echo "::warning::未在 ${debian_repo_url} 找到适配 ${short_version} 的 Debian 分支，跳过 Debian 补丁并沿用仓库配置基线。"
  if [[ "$strict" == "1" ]]; then
    exit 1
  fi
  exit 0
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
debian_repo="${tmp_dir}/debian-linux"

echo "==> Cloning Debian kernel packaging branch: ${selected_branch}"
git clone --depth 1 --branch "$selected_branch" --single-branch "$debian_repo_url" "$debian_repo"

changelog_header=$(head -n 1 "${debian_repo}/debian/changelog")
deb_pkg_version=""
deb_short_version=""
changelog_re='^linux[[:space:]]+\(([^)]+)\)'
if [[ "$changelog_header" =~ $changelog_re ]]; then
  deb_pkg_version="${BASH_REMATCH[1]}"
  if [[ "$deb_pkg_version" =~ ^([0-9]+\.[0-9]+) ]]; then
    deb_short_version="${BASH_REMATCH[1]}"
  fi
fi

if [[ -z "$deb_short_version" ]]; then
  echo "ERROR: failed to parse version from debian/changelog: ${changelog_header}" >&2
  exit 1
fi

echo "==> Debian packaging version: ${deb_pkg_version} (series ${deb_short_version}, target ${short_version})"

if [[ "$deb_short_version" != "$short_version" ]]; then
  echo "::warning::Debian 分支 ${selected_branch} 当前版本为 ${deb_pkg_version} (${deb_short_version})，与目标内核 ${short_version} 不匹配；跳过 Debian 补丁并沿用仓库配置基线。"
  if [[ "$strict" == "1" ]]; then
    exit 1
  fi
  exit 0
fi

if [[ -f "${debian_repo}/debian/patches/series" ]] && grep -qvE '^[[:space:]]*(#|$)' "${debian_repo}/debian/patches/series"; then
  if ! command -v quilt >/dev/null 2>&1; then
    echo "ERROR: quilt is required to apply Debian patches." >&2
    exit 1
  fi
  echo "==> Applying Debian quilt patches from ${selected_branch}"
  QUILT_PATCHES="${debian_repo}/debian/patches" quilt push -a
  rm -rf .pc
else
  echo "==> No Debian patches listed in series; skipping quilt."
fi

config_fragments=("${debian_repo}/debian/config/config")
if [[ "$debian_arch" == "amd64" && -f "${debian_repo}/debian/config/kernelarch-x86/config" ]]; then
  config_fragments+=("${debian_repo}/debian/config/kernelarch-x86/config")
fi
config_fragments+=("${debian_repo}/debian/config/${debian_arch}/config")

for fragment in "${config_fragments[@]}"; do
  if [[ ! -f "$fragment" ]]; then
    echo "ERROR: expected Debian config fragment not found: ${fragment}" >&2
    exit 1
  fi
done

echo "==> Generating ${debian_defconfig}.config via Debian kconfig.py (${config_fragments[*]})"
merged_config="${tmp_dir}/${debian_defconfig}.config"
PYTHONPATH="${debian_repo}/debian/lib/python${PYTHONPATH:+:$PYTHONPATH}" \
  python3 "${debian_repo}/debian/bin/kconfig.py" \
    -o RUST=n \
    "$merged_config" \
    "${config_fragments[@]}"

cp -f "$merged_config" "$config_dest"
echo "==> Wrote Debian base config to ${config_dest} ($(wc -l < "$config_dest") lines)"
