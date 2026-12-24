#!/bin/bash

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Detect ROS_DISTRO if not already set (e.g., custom base images)
if [ -z "${ROS_DISTRO:-}" ]; then
  ROS_DISTRO=$(find /opt/ros -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | head -n 1 || true)
fi
if [ -z "${ROS_DISTRO:-}" ]; then
  echo "Error: Could not determine ROS_DISTRO." >&2
  exit 1
fi
export ROS_DISTRO

# Source ROS environment if available
if [ -f "/opt/ros/${ROS_DISTRO}/setup.bash" ]; then
  set +u
  # shellcheck disable=SC1090
  source "/opt/ros/${ROS_DISTRO}/setup.bash"
  set -u
fi

# Detect OS info from /etc/os-release
# shellcheck disable=SC1091
source /etc/os-release
OS_NAME="${ID:-ubuntu}"
OS_VERSION="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
ARCH="$(dpkg --print-architecture)"
export OS_NAME OS_VERSION ARCH

if [ -z "${OS_VERSION}" ]; then
  echo "Error: Could not determine OS codename from /etc/os-release." >&2
  exit 1
fi

echo "=== ROS 2 Debian Build Environment ==="
echo "ROS_DISTRO : ${ROS_DISTRO}"
echo "OS         : ${OS_NAME} (${OS_VERSION})"
echo "ARCH       : ${ARCH}"

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s}"
}

expand_placeholders() {
  local s="$1"
  s="${s//\$\{ARCH\}/${ARCH}}"
  s="${s//\$ARCH/${ARCH}}"
  s="${s//\$\{OS_VERSION\}/${OS_VERSION}}"
  s="${s//\$OS_VERSION/${OS_VERSION}}"
  s="${s//\$\{UBUNTU_CODENAME\}/${OS_VERSION}}"
  s="${s//\$UBUNTU_CODENAME/${OS_VERSION}}"
  s="${s//\$\{OS_NAME\}/${OS_NAME}}"
  s="${s//\$OS_NAME/${OS_NAME}}"
  s="${s//\$\{ROS_DISTRO\}/${ROS_DISTRO}}"
  s="${s//\$ROS_DISTRO/${ROS_DISTRO}}"
  printf '%s' "${s}"
}

# Generate fallback /etc/dpkg/shlibs.default entries for installed APT packages
# (e.g., CPack-built third-party PPA packages) that ship versioned shared
# libraries without DEBIAN/shlibs or DEBIAN/symbols metadata.
populate_missing_shlibs() {
  python3 - <<'PY'
import glob
import os
import re
import subprocess

SHLIBS_DEFAULT = "/etc/dpkg/shlibs.default"


def get_ld_dirs():
    raw_dirs = {"/lib", "/usr/lib", "/usr/local/lib"}

    def parse_conf(path, visited):
        if path in visited or not os.path.isfile(path):
            return
        visited.add(path)
        try:
            with open(path, "r", errors="ignore") as f:
                for raw in f:
                    line = raw.split("#", 1)[0].strip()
                    if not line:
                        continue
                    if line.startswith("include "):
                        pattern = line[len("include "):].strip()
                        if not os.path.isabs(pattern):
                            pattern = os.path.join(os.path.dirname(path), pattern)
                        for inc in sorted(glob.glob(pattern)):
                            parse_conf(inc, visited)
                    else:
                        raw_dirs.add(line)
        except OSError:
            pass

    parse_conf("/etc/ld.so.conf", set())

    for d in os.environ.get("LD_LIBRARY_PATH", "").split(":"):
        if d:
            raw_dirs.add(d)

    for pattern in ("/opt/ros/*/lib", "/opt/ros/*/opt/*/lib"):
        for d in glob.glob(pattern):
            if os.path.isdir(d):
                raw_dirs.add(d)

    resolved = set()
    for d in raw_dirs:
        if os.path.isdir(d):
            resolved.add(os.path.normpath(d))
            resolved.add(os.path.realpath(d))
    return resolved


def split_soname(soname):
    m = re.match(r"^(.+)\.so\.(.+)$", soname)
    if m:
        return m.group(1), m.group(2)
    m = re.match(r"^(.+)-(\d.*)\.so$", soname)
    if m:
        return m.group(1), m.group(2)
    return None


def has_nonempty_file(path):
    return os.path.isfile(path) and os.path.getsize(path) > 0


existing_keys = set()
if os.path.isfile(SHLIBS_DEFAULT):
    with open(SHLIBS_DEFAULT, "r", errors="ignore") as f:
        for line in f:
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            parts = stripped.split()
            if len(parts) >= 2 and parts[0].endswith(":"):
                parts = parts[1:]
            if len(parts) >= 2:
                existing_keys.add((parts[0], parts[1]))

ld_dirs = get_ld_dirs()
readelf_env = dict(os.environ, LC_ALL="C")
new_entries = []

for lst in sorted(glob.glob("/var/lib/dpkg/info/*.list")):
    base = lst[:-5]
    if has_nonempty_file(base + ".shlibs") or has_nonempty_file(base + ".symbols"):
        continue

    pkg = os.path.basename(base).split(":")[0]
    try:
        with open(lst, "r", errors="ignore") as f:
            paths = [line.strip() for line in f]
    except OSError:
        continue

    elf_libs = []
    for p in paths:
        if ".so" not in p:
            continue
        name = os.path.basename(p)
        if not re.search(r"\.so(\.|$)", name):
            continue
        parent = os.path.dirname(p)
        if os.path.normpath(parent) not in ld_dirs and os.path.realpath(parent) not in ld_dirs:
            continue
        if os.path.islink(p) or not os.path.isfile(p):
            continue
        try:
            with open(p, "rb") as bf:
                if bf.read(4) != b"\x7fELF":
                    continue
        except OSError:
            continue
        elf_libs.append(p)

    if not elf_libs:
        continue

    res = subprocess.run(
        ["readelf", "-d", *elf_libs],
        capture_output=True,
        text=True,
        env=readelf_env,
        check=False,
    )
    for soname in re.findall(r"\(SONAME\)\s+Library soname:\s+\[([^\]]+)\]", res.stdout):
        parsed = split_soname(soname)
        if not parsed:
            continue
        key = (parsed[0], parsed[1])
        if key in existing_keys:
            continue
        existing_keys.add(key)
        new_entries.append((parsed[0], parsed[1], pkg))

if new_entries:
    os.makedirs(os.path.dirname(SHLIBS_DEFAULT), exist_ok=True)
    with open(SHLIBS_DEFAULT, "a") as f:
        for libname, libver, pkg in new_entries:
            line = f"{libname} {libver} {pkg}"
            f.write(line + "\n")
            print(f"Added fallback shlibs entry: {line}")
PY
}

# Configure optional extra APT repositories
# Supported line formats:
#   deb [arch=$ARCH] https://example.com/ppa $OS_VERSION main | https://example.com/ppa/ppa.key
#   deb [trusted=yes] https://example.com/ppa $OS_VERSION main
if [ -n "${EXTRA_APT_REPOS:-}" ]; then
  echo "=== Configuring extra APT repositories ==="
  mkdir -p /usr/share/keyrings
  repo_idx=0
  while IFS= read -r raw_line || [ -n "${raw_line}" ]; do
    line="$(trim "${raw_line}")"
    if [ -z "${line}" ] || [[ "${line}" == \#* ]]; then
      continue
    fi
    repo_idx=$((repo_idx + 1))

    if [[ "${line}" == *"|"* ]]; then
      repo_part="$(trim "${line%%|*}")"
      key_url="$(trim "${line#*|}")"
      repo_part="$(expand_placeholders "${repo_part}")"
      key_url="$(expand_placeholders "${key_url}")"

      keyring_path="/usr/share/keyrings/extra-repo-${repo_idx}.gpg"
      tmp_key="$(mktemp)"
      echo "Fetching APT key: ${key_url}"
      curl -fsSL "${key_url}" -o "${tmp_key}"
      if grep -q "BEGIN PGP PUBLIC KEY BLOCK" "${tmp_key}"; then
        gpg --dearmor < "${tmp_key}" > "${keyring_path}"
      else
        cp "${tmp_key}" "${keyring_path}"
      fi
      chmod 0644 "${keyring_path}"
      rm -f "${tmp_key}"

      if [[ "${repo_part}" == *"["*"]"* ]]; then
        if [[ "${repo_part}" != *"signed-by="* ]]; then
          repo_part="${repo_part/]/ signed-by=${keyring_path}]}"
        fi
      else
        repo_part="$(printf '%s' "${repo_part}" | sed -E "s|^([[:space:]]*deb(-src)?)[[:space:]]+|\1 [signed-by=${keyring_path}] |")"
      fi
    else
      repo_part="$(expand_placeholders "${line}")"
    fi

    echo "Adding APT repo: ${repo_part}"
    printf '%s\n' "${repo_part}" > "/etc/apt/sources.list.d/extra-repo-${repo_idx}.list"
  done <<< "${EXTRA_APT_REPOS}"
fi

# Configure optional extra rosdep YAML sources (higher precedence than 20-default.list)
if [ -n "${EXTRA_ROSDEP_URLS:-}" ]; then
  echo "=== Configuring extra rosdep sources ==="
  extra_rosdep_list="/etc/ros/rosdep/sources.list.d/10-extra-rosdep.list"
  : > "${extra_rosdep_list}"
  while IFS= read -r raw_line || [ -n "${raw_line}" ]; do
    line="$(trim "${raw_line}")"
    if [ -z "${line}" ] || [[ "${line}" == \#* ]]; then
      continue
    fi
    line="$(expand_placeholders "${line}")"
    if [[ "${line}" == yaml\ * ]] || [[ "${line}" == gbpdistro\ * ]]; then
      printf '%s\n' "${line}" >> "${extra_rosdep_list}"
    else
      printf 'yaml %s\n' "${line}" >> "${extra_rosdep_list}"
    fi
    echo "Adding rosdep source: ${line}"
  done <<< "${EXTRA_ROSDEP_URLS}"
fi

# Run optional pre-build hook inside container
if [ -n "${BEFORE_BUILD:-}" ]; then
  echo "=== Running before_build hook ==="
  bash -euo pipefail -c "${BEFORE_BUILD}"
fi

# Run rosdep update only for the target ROS_DISTRO with exponential-backoff retries
# to avoid GitHub rate limits (HTTP 429) from fetching all EOL distributions.
rosdep_update_with_retry() {
  local attempt=1
  local max_attempts=5
  local delay=5

  while true; do
    if rosdep update --include-eol-distros --rosdistro "${ROS_DISTRO}"; then
      return 0
    fi
    if [ "${attempt}" -ge "${max_attempts}" ]; then
      echo "Error: rosdep update failed after ${max_attempts} attempts." >&2
      return 1
    fi
    echo "Warning: rosdep update failed (attempt ${attempt}/${max_attempts}); retrying in ${delay}s..." >&2
    sleep "${delay}"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
}

# Refresh only the local /repository/rosdep.yaml entry in the rosdep cache
# without re-fetching remote sources from GitHub on every package build.
update_local_rosdep_cache() {
  python3 - <<'PY'
import os
from rosdep2.cache_tools import write_atomic, write_cache_file
from rosdep2.sources_list import (
    CACHE_INDEX,
    download_rosdep_data,
    get_sources_cache_dir,
)

local_url = "file:///repository/rosdep.yaml"
cache_dir = get_sources_cache_dir()
rosdep_data = download_rosdep_data(local_url)
write_cache_file(cache_dir, local_url, rosdep_data)

index_path = os.path.join(cache_dir, CACHE_INDEX)
entry = f"yaml {local_url} \n"
lines = []
if os.path.exists(index_path):
    with open(index_path, "r") as f:
        lines = f.readlines()

if not any(line.strip() == f"yaml {local_url}" for line in lines):
    header = [line for line in lines if line.startswith("#")]
    body = [line for line in lines if not line.startswith("#")]
    write_atomic(index_path, "".join(header) + entry + "".join(body))
PY
}

# Initial APT & rosdep update
apt-get update
if [ -n "${EXTRA_APT_PACKAGES:-}" ]; then
  echo "=== Installing extra APT packages ==="
  read -r -a extra_pkgs <<< "${EXTRA_APT_PACKAGES}"
  apt-get install -y --no-install-recommends "${extra_pkgs[@]}"
fi
rosdep_update_with_retry

# Prepare isolated build workspace so mounted /workspace is never modified
SOURCE_DIR="${SOURCE_DIR:-.}"
if [ ! -d "/workspace/${SOURCE_DIR}" ]; then
  echo "Error: Source directory /workspace/${SOURCE_DIR} does not exist." >&2
  exit 1
fi

BUILD_ROOT="/tmp/deb-build-ws"
rm -rf "${BUILD_ROOT}"
mkdir -p "${BUILD_ROOT}/src" /repository /archives
cp -a "/workspace/${SOURCE_DIR}/." "${BUILD_ROOT}/src/"

# Configure DEB_BUILD_OPTIONS (parallel jobs and optional nocheck)
PARALLEL_JOBS="${PARALLEL:-$(nproc)}"
DEB_BUILD_OPTIONS_VAL="parallel=${PARALLEL_JOBS}"
if [ "${SKIP_TESTS:-false}" = "true" ]; then
  DEB_BUILD_OPTIONS_VAL="${DEB_BUILD_OPTIONS_VAL} nocheck"
fi
export DEB_BUILD_OPTIONS="${DEB_BUILD_OPTIONS_VAL}"

# Build colcon list arguments
COLCON_ARGS=(--topological-order)
if [ -n "${PACKAGES_SELECT:-}" ]; then
  read -r -a sel_pkgs <<< "${PACKAGES_SELECT}"
  COLCON_ARGS+=(--packages-select "${sel_pkgs[@]}")
fi
if [ -n "${PACKAGES_IGNORE:-}" ]; then
  read -r -a ign_pkgs <<< "${PACKAGES_IGNORE}"
  COLCON_ARGS+=(--packages-ignore "${ign_pkgs[@]}")
fi

# Build rosdep skip-keys arguments
ROSDEP_SKIP_ARGS=()
if [ -n "${ROSDEP_SKIP_KEYS:-}" ]; then
  for key in ${ROSDEP_SKIP_KEYS}; do
    ROSDEP_SKIP_ARGS+=(--skip-keys "${key}")
  done
fi

APT_LOCAL_LIST="/etc/apt/sources.list.d/actions-local.list"
ROSDEP_LOCAL_LIST="/etc/ros/rosdep/sources.list.d/00-actions-local.list"

cd "${BUILD_ROOT}/src"
PKG_LIST="$(colcon list "${COLCON_ARGS[@]}")"

if [ -z "${PKG_LIST}" ]; then
  echo "Error: No ROS 2 packages found in /workspace/${SOURCE_DIR}." >&2
  exit 1
fi

echo "=== Packages to build (topological order) ==="
printf '%s\n' "${PKG_LIST}"

local_repo_initialized=false

while IFS=$'\t' read -r pkg_name pkg_path _pkg_type; do
  [ -z "${pkg_name}" ] && continue

  echo "========================================"
  echo "Building package: ${pkg_name} (${pkg_path})"
  echo "========================================"

  (
    cd "${BUILD_ROOT}/src/${pkg_path}"

    if [ "${local_repo_initialized}" = "true" ]; then
      apt-get update \
        -o Dir::Etc::sourcelist="sources.list.d/actions-local.list" \
        -o Dir::Etc::sourceparts="-" \
        -o APT::Get::List-Cleanup="0"
      update_local_rosdep_cache
    fi

    rosdep install -y --ignore-src --from-paths . --rosdistro "${ROS_DISTRO}" \
      ${ROSDEP_SKIP_ARGS[@]+"${ROSDEP_SKIP_ARGS[@]}"}

    # Re-source ROS setup in case newly installed local packages added environment hooks
    if [ -f "/opt/ros/${ROS_DISTRO}/setup.bash" ]; then
      set +u
      # shellcheck disable=SC1090
      source "/opt/ros/${ROS_DISTRO}/setup.bash"
      set -u
    fi

    if [ ! -d debian ]; then
      bloom-generate rosdebian \
        --os-name "${OS_NAME}" \
        --os-version "${OS_VERSION}" \
        --ros-distro "${ROS_DISTRO}"
    else
      echo "Existing debian/ directory detected; skipping bloom-generate."
    fi

    populate_missing_shlibs

    chmod +x debian/rules
    if [ "$(id -u)" -eq 0 ]; then
      ./debian/rules binary
    else
      fakeroot debian/rules binary
    fi

    apt_name="$(awk '$1 == "Package:" { print $2; exit }' debian/control)"
    parent_dir="$(cd .. && pwd)"

    shopt -s nullglob
    deb_files=("${parent_dir}/${apt_name}"_*.deb)
    shopt -u nullglob

    if [ "${#deb_files[@]}" -eq 0 ]; then
      echo "Error: No .deb file generated for ${apt_name} in ${parent_dir}." >&2
      exit 1
    fi

    for deb_path in "${deb_files[@]}"; do
      echo "Generated: $(basename "${deb_path}")"
      cp "${deb_path}" /archives/
      chmod 0644 "/archives/$(basename "${deb_path}")"
      ln -sf "${deb_path}" /repository/
    done

    cd /repository
    dpkg-scanpackages --multiversion . > Packages
    if [ ! -e "${APT_LOCAL_LIST}" ]; then
      echo "deb [trusted=yes] file:///repository ./" > "${APT_LOCAL_LIST}"
    fi

    printf '%s:\n  %s: [%s]\n' "${pkg_name}" "${OS_NAME}" "${apt_name}" >> /repository/rosdep.yaml
    if [ ! -e "${ROSDEP_LOCAL_LIST}" ]; then
      echo "yaml file:///repository/rosdep.yaml" > "${ROSDEP_LOCAL_LIST}"
    fi
  )

  local_repo_initialized=true
done <<< "${PKG_LIST}"

echo "=== Build complete ==="
ls -lh /archives/*.deb
