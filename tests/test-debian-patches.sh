#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT

# 构造本地模拟的 Debian kernel-team/linux.git 仓库，包含：
# - debian/7.3/forky 与 debian/7.3/trixie-backports（应忽略 backports 选 forky）
# - debian/8.1/duke（验证未来新发行代号无需写死）
# - debian/latest 指向 7.4-1~exp1（验证无 7.4/* 分支时回退到 debian/latest，而 7.5 时安全跳过）
setup_mock_debian_repo() {
  local work="${test_root}/debian-src"
  git init -q -b debian/latest "$work"
  git -C "$work" config user.name test
  git -C "$work" config user.email test@example.com

  mkdir -p "$work/debian/bin" "$work/debian/lib/python/debian_linux" \
           "$work/debian/config/amd64" "$work/debian/config/arm64" \
           "$work/debian/patches/debian"

  cat > "$work/debian/lib/python/debian_linux/kconfig.py" <<'PY'
from collections import OrderedDict

class KconfigFile(OrderedDict):
    def read(self, f):
        for line in f:
            line = line.strip()
            if line.startswith("CONFIG_"):
                k, v = line[7:].split("=", 1)
                self.set(k, v)
            elif line.startswith("# CONFIG_") and line.endswith(" is not set"):
                self.set(line[9:-11], "n")
    def set(self, k, v):
        self[k] = v
    def __str__(self):
        out = []
        for k, v in self.items():
            if v == "n":
                out.append(f"# CONFIG_{k} is not set")
            else:
                out.append(f"CONFIG_{k}={v}")
        return "\n".join(out) + "\n"
PY

  cat > "$work/debian/bin/kconfig.py" <<'PY'
#!/usr/bin/env python3
import optparse, re
from debian_linux.kconfig import KconfigFile

def opt_cb(option, opt, value, parser):
    m = re.match(r'^\s*(\S+)=(\S+)\s*$', value)
    getattr(parser.values, option.dest)[m.group(1)] = m.group(2)

parser = optparse.OptionParser()
parser.add_option("-o", "--override", action="callback", callback=opt_cb, default={}, dest="overrides", type="string")
opts, args = parser.parse_args()
kc = KconfigFile()
for c in args[1:]:
    with open(c) as fh:
        kc.read(fh)
for k, v in opts.overrides.items():
    kc.set(k, v)
with open(args[0], "w") as fh:
    fh.write(str(kc))
PY
  chmod +x "$work/debian/bin/kconfig.py"
  ln -s ../lib/python/debian_linux "$work/debian/bin/debian_linux"

  commit_branch() {
    local branch="$1" version="$2" marker="$3"
    git -C "$work" checkout -q -B "$branch"
    printf 'linux (%s) experimental; urgency=medium\n\n  * mock release\n' "$version" > "$work/debian/changelog"
    printf 'CONFIG_COMMON=y\nCONFIG_RUST=y\nCONFIG_BRANCH_MARKER="%s"\n' "$marker" > "$work/debian/config/config"
    printf 'CONFIG_AMD64_ONLY=y\n' > "$work/debian/config/amd64/config"
    printf 'CONFIG_ARM64_ONLY=y\n' > "$work/debian/config/arm64/config"
    printf 'debian/marker.patch\n' > "$work/debian/patches/series"
    cat > "$work/debian/patches/debian/marker.patch" <<EOF
--- a/README.mock
+++ b/README.mock
@@ -1 +1 @@
-base
+patched-${marker}
EOF
    git -C "$work" add -A
    git -C "$work" commit -qm "release ${branch} ${version}"
  }

  commit_branch "debian/7.3/trixie-backports" "7.3.8-1~bpo13+1" "7.3-bpo"
  commit_branch "debian/7.3/forky" "7.3.11-1" "7.3-forky"
  commit_branch "debian/8.1/duke" "8.1.2-1" "8.1-duke"
  commit_branch "debian/latest" "7.4-1~exp1" "7.4-latest"

  git clone -q --bare "$work" "${test_root}/debian-remote.git"
}

setup_mock_quilt() {
  mkdir -p "${test_root}/bin"
  cat > "${test_root}/bin/quilt" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == "push" && "$2" == "-a" ]]
mkdir -p .pc
while IFS= read -r p; do
  [[ -z "$p" || "$p" == \#* ]] && continue
  patch -p1 < "${QUILT_PATCHES}/${p}"
done < "${QUILT_PATCHES}/series"
SH
  chmod +x "${test_root}/bin/quilt"
}

run_case() {
  local case_name="$1" arch="$2" ver="$3"
  local case_dir="${test_root}/case-${case_name}"
  mkdir -p "${case_dir}/linux" "${case_dir}/ws"
  printf 'base\n' > "${case_dir}/linux/README.mock"
  printf 'CONFIG_BASELINE_KEPT=y\n' > "${case_dir}/ws/x86-64.config"
  printf 'CONFIG_BASELINE_KEPT=y\n' > "${case_dir}/ws/arm64.config"
  (
    cd "${case_dir}/linux"
    PATH="${test_root}/bin:${PATH}" \
    GITHUB_WORKSPACE="${case_dir}/ws" \
    DEBIAN_KERNEL_REPO="file://${test_root}/debian-remote.git" \
    bash "${repo_root}/scripts/apply-debian-patches.sh" "$arch" "$ver"
  )
}

setup_mock_debian_repo
setup_mock_quilt

# 1. 7.4 无 debian/7.4/* 分支，应命中 debian/latest (7.4-1~exp1)，无 ./debian 软链和 .pc 残留
run_case "74-amd64" x86_64 7.4
[[ $(cat "${test_root}/case-74-amd64/linux/README.mock") == "patched-7.4-latest" ]]
[[ ! -e "${test_root}/case-74-amd64/linux/debian" ]]
[[ ! -e "${test_root}/case-74-amd64/linux/.pc" ]]
grep -qx 'CONFIG_BRANCH_MARKER="7.4-latest"' "${test_root}/case-74-amd64/ws/x86-64.config"
grep -qx 'CONFIG_AMD64_ONLY=y' "${test_root}/case-74-amd64/ws/x86-64.config"
grep -qx '# CONFIG_RUST is not set' "${test_root}/case-74-amd64/ws/x86-64.config"

# 2. 7.3 同时存在 forky 与 trixie-backports，应选择 forky
run_case "73-arm64" arm64 7.3.11
[[ $(cat "${test_root}/case-73-arm64/linux/README.mock") == "patched-7.3-forky" ]]
grep -qx 'CONFIG_BRANCH_MARKER="7.3-forky"' "${test_root}/case-73-arm64/ws/arm64.config"
grep -qx 'CONFIG_ARM64_ONLY=y' "${test_root}/case-73-arm64/ws/arm64.config"

# 3. 未来新代号 debian/8.1/duke 也能自动匹配
run_case "81-amd64" x86_64 8.1
[[ $(cat "${test_root}/case-81-amd64/linux/README.mock") == "patched-8.1-duke" ]]
grep -qx 'CONFIG_BRANCH_MARKER="8.1-duke"' "${test_root}/case-81-amd64/ws/x86-64.config"

# 4. 目标 7.5 领先于 debian/latest (7.4-1~exp1) 时，应安全跳过补丁并保留原基线配置
run_case "75-fallback" x86_64 7.5.0
[[ $(cat "${test_root}/case-75-fallback/linux/README.mock") == "base" ]]
grep -qx 'CONFIG_BASELINE_KEPT=y' "${test_root}/case-75-fallback/ws/x86-64.config"

echo 'Debian 补丁与 kconfig 生成测试通过：分支探测、latest 校验、补丁清理与滞后兜底均正常。'
