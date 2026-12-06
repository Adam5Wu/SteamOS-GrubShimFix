#!/usr/bin/env bash
set -euo pipefail

# Checks Valve's official holo-main package mirror for newer SteamOS GRUB builds
# and inspects kernel.img inside the latest binary package to see whether Valve
# has integrated upstream commit 089d0567 (or GRUB 2.16+).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../config/steamos-grub.env
source "${REPO_ROOT}/config/steamos-grub.env"

MIRROR_BIN_URL="https://steamdeck-packages.steamos.cloud/archlinux-mirror/${STEAMOS_REPO_BRANCH}/os/x86_64/"
MIRROR_SRC_URL="https://steamdeck-packages.steamos.cloud/archlinux-mirror/sources/${STEAMOS_REPO_BRANCH}/"
PINNED_VER="${STEAMOS_GRUB_EPOCH}:${STEAMOS_GRUB_PKGVER}-${STEAMOS_GRUB_PKGREL}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

echo "==> Checking ${MIRROR_BIN_URL}"
echo "    Pinned version: ${PINNED_VER}"

INDEX_HTML="${TMP_DIR}/index.html"
curl -fsSL --retry 3 --retry-delay 5 -o "${INDEX_HTML}" "${MIRROR_BIN_URL}"

# Extract grub binary package filenames (excluding grub-debug and .sig)
LATEST_PKG="$(
  python3 - "${INDEX_HTML}" <<'PYEOF'
import re
import sys
import urllib.parse

with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    html = f.read()
matches = re.findall(r'href="(grub-[^"]+-x86_64\.pkg\.tar\.zst)"', html)
candidates = []
for raw in matches:
    name = urllib.parse.unquote(raw)
    if name.startswith("grub-debug-"):
        continue
    # grub-<epoch>:<pkgver>-<pkgrel>-x86_64.pkg.tar.zst
    m = re.match(r'^grub-(?:(\d+):)?([0-9.]+)-([0-9.]+)-x86_64\.pkg\.tar\.zst$', name)
    if not m:
        continue
    epoch = int(m.group(1) or 0)
    pkgver_parts = tuple(int(x) for x in m.group(2).split('.'))
    pkgrel_parts = tuple(int(x) for x in m.group(3).split('.'))
    ver_str = f"{epoch}:{m.group(2)}-{m.group(3)}"
    candidates.append(((epoch, pkgver_parts, pkgrel_parts), ver_str, raw, name))

if not candidates:
    raise SystemExit("ERROR: No grub binary packages found in mirror listing")

candidates.sort(key=lambda x: x[0])
best = candidates[-1]
print(f"{best[1]}\t{best[2]}\t{best[3]}")
PYEOF
)"

IFS=$'\t' read -r LATEST_VER LATEST_HREF LATEST_NAME <<< "${LATEST_PKG}"
echo "    Latest version: ${LATEST_VER} (${LATEST_NAME})"

echo "==> Downloading ${LATEST_NAME} to inspect kernel.img..."
curl -fsSL --retry 3 --retry-delay 5 \
  -o "${TMP_DIR}/latest.pkg.tar.zst" \
  "${MIRROR_BIN_URL}${LATEST_HREF}"

tar --zstd -xf "${TMP_DIR}/latest.pkg.tar.zst" -C "${TMP_DIR}" usr/lib/grub/x86_64-efi/kernel.img
KERNEL_IMG="${TMP_DIR}/usr/lib/grub/x86_64-efi/kernel.img"

UPSTREAM_FIXED="false"
if grep -aqF 'grub_efi_get_secureboot_real' "${KERNEL_IMG}" && \
   grep -aqF 'MokSBState check enabled in GRUB:' "${KERNEL_IMG}"; then
  UPSTREAM_FIXED="true"
fi

HAS_UPDATE="false"
if [[ "${LATEST_VER}" != "${PINNED_VER}" ]]; then
  HAS_UPDATE="true"
fi

SRC_ENC_VER="${LATEST_VER/:/%3A}"
LATEST_SRC_URL="${MIRROR_SRC_URL}grub-${SRC_ENC_VER}.src.tar.gz"

echo "    has_update     : ${HAS_UPDATE}"
echo "    upstream_fixed : ${UPSTREAM_FIXED}"
echo "    latest_src_url : ${LATEST_SRC_URL}"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "pinned_version=${PINNED_VER}"
    echo "latest_version=${LATEST_VER}"
    echo "latest_pkg_name=${LATEST_NAME}"
    echo "latest_src_url=${LATEST_SRC_URL}"
    echo "has_update=${HAS_UPDATE}"
    echo "upstream_fixed=${UPSTREAM_FIXED}"
  } >> "${GITHUB_OUTPUT}"
fi
