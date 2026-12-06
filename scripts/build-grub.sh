#!/usr/bin/env bash
set -euo pipefail

# Build patched SteamOS GRUB standalone grubx64.efi + matching x86_64-efi modules.
# Expected to run inside an Arch Linux environment as a non-root user (required by makepkg).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Load defaults from config/steamos-grub.env, preserving any explicit env overrides.
_OVR_SRC_URL="${STEAMOS_GRUB_SRC_URL:-}"
_OVR_SRC_SHA256="${STEAMOS_GRUB_SRC_SHA256:-}"
_OVR_PKGREL_SUFFIX="${SHIMFIX_PKGREL_SUFFIX:-}"
_OVR_OUT_DIR="${OUT_DIR:-}"
_OVR_WORK_DIR="${WORK_DIR:-}"

# shellcheck source=../config/steamos-grub.env
source "${REPO_ROOT}/config/steamos-grub.env"

STEAMOS_GRUB_SRC_URL="${_OVR_SRC_URL:-${STEAMOS_GRUB_SRC_URL}}"
STEAMOS_GRUB_SRC_SHA256="${_OVR_SRC_SHA256:-${STEAMOS_GRUB_SRC_SHA256}}"
SHIMFIX_PKGREL_SUFFIX="${_OVR_PKGREL_SUFFIX:-${SHIMFIX_PKGREL_SUFFIX}}"
OUT_DIR="${_OVR_OUT_DIR:-${REPO_ROOT}/dist}"
WORK_DIR="${_OVR_WORK_DIR:-/tmp/steamos-grub-build}"

if [[ "$(id -u)" -eq 0 ]]; then
  echo "ERROR: build-grub.sh must run as a non-root user (makepkg refuses root)." >&2
  exit 1
fi

echo "==> SteamOS-GrubShimFix build starting"
echo "    Source URL : ${STEAMOS_GRUB_SRC_URL}"
echo "    Expected   : ${STEAMOS_GRUB_SRC_SHA256}"
echo "    Work dir   : ${WORK_DIR}"
echo "    Output dir : ${OUT_DIR}"

mkdir -p "${WORK_DIR}" "${OUT_DIR}"
find "${WORK_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
find "${OUT_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +

SRC_ARCHIVE="${WORK_DIR}/steamos-grub.src.tar.gz"
echo "==> Downloading Valve SteamOS GRUB source archive..."
curl -fSL --retry 3 --retry-delay 5 -o "${SRC_ARCHIVE}" "${STEAMOS_GRUB_SRC_URL}"

ACTUAL_SHA256="$(sha256sum "${SRC_ARCHIVE}" | awk '{print $1}')"
echo "    Downloaded SHA256: ${ACTUAL_SHA256}"
if [[ -n "${STEAMOS_GRUB_SRC_SHA256}" && "${STEAMOS_GRUB_SRC_SHA256}" != "SKIP" ]]; then
  if [[ "${ACTUAL_SHA256,,}" != "${STEAMOS_GRUB_SRC_SHA256,,}" ]]; then
    echo "ERROR: SHA256 mismatch!" >&2
    echo "  Expected: ${STEAMOS_GRUB_SRC_SHA256,,}" >&2
    echo "  Actual  : ${ACTUAL_SHA256,,}" >&2
    exit 1
  fi
  echo "    SHA256 verified OK."
else
  echo "    WARNING: SHA256 verification skipped (STEAMOS_GRUB_SRC_SHA256=${STEAMOS_GRUB_SRC_SHA256:-empty})."
fi

EXTRACT_DIR="${WORK_DIR}/extract"
mkdir -p "${EXTRACT_DIR}"
echo "==> Extracting source archive..."
tar -xzf "${SRC_ARCHIVE}" -C "${EXTRACT_DIR}"

PKG_DIR="${EXTRACT_DIR}/grub"
if [[ ! -f "${PKG_DIR}/PKGBUILD" ]]; then
  echo "ERROR: Expected ${PKG_DIR}/PKGBUILD inside source archive." >&2
  exit 1
fi

# Pin bundled bare git mirrors locally so makepkg builds 100% offline against
# the exact grub and gnulib commits shipped in Valve's source archive.
if [[ -d "${PKG_DIR}/grub" ]]; then
  mv "${PKG_DIR}/grub" "${PKG_DIR}/_bundled_grub.git"
fi
if [[ -d "${PKG_DIR}/gnulib" ]]; then
  mv "${PKG_DIR}/gnulib" "${PKG_DIR}/_bundled_gnulib.git"
fi

# Allow local file:// clones in git 2.38+
git config --global protocol.file.allow always
git config --global safe.directory '*'

echo "==> Copying shim-fix patch(es) and rewriting PKGBUILD..."
mapfile -t PATCH_FILES < <(find "${REPO_ROOT}/patches" -maxdepth 1 -type f -name 'steamos-*.patch' | sort)
if [[ "${#PATCH_FILES[@]}" -eq 0 ]]; then
  echo "ERROR: No steamos-*.patch files found in ${REPO_ROOT}/patches" >&2
  exit 1
fi

for p in "${PATCH_FILES[@]}"; do
  cp "${p}" "${PKG_DIR}/"
  echo "    Staged patch: $(basename "${p}")"
done

python3 - "${PKG_DIR}" "${SHIMFIX_PKGREL_SUFFIX}" "${PATCH_FILES[@]}" <<'PYEOF'
import hashlib
import os
import re
import sys

pkg_dir = sys.argv[1]
suffix = sys.argv[2]
patch_paths = sys.argv[3:]

pkgbuild_path = os.path.join(pkg_dir, "PKGBUILD")
with open(pkgbuild_path, "r", encoding="utf-8") as f:
    text = f.read()

# 1. Tag GRUB's PACKAGE_VERSION (leaving pkgrel strictly numeric for makepkg)
if suffix:
    pv_pat = re.compile(r'PACKAGE_VERSION="\$\{epoch\}:\$\{pkgver\}-\$\{pkgrel\}"')
    text, n_pv = pv_pat.subn(
        f'PACKAGE_VERSION="${{epoch}}:${{pkgver}}-${{pkgrel}}.{suffix}"',
        text,
        count=1,
    )
    if n_pv != 1:
        raise SystemExit("ERROR: Could not locate PACKAGE_VERSION= in PKGBUILD")
    print(f"    Updated PACKAGE_VERSION suffix -> .{suffix}")

# 2. Rewrite upstream git URLs to bundled local mirrors (offline + reproducible)
grub_bare = os.path.join(pkg_dir, "_bundled_grub.git")
gnulib_bare = os.path.join(pkg_dir, "_bundled_gnulib.git")

if os.path.isdir(grub_bare):
    grub_pat = re.compile(
        r'"git\+https://[^"\s]*/grub\.git(#tag=[^"?]+)?(?:\?signed)?"'
    )
    def repl_grub(match):
        tag_part = match.group(1) or ""
        return f'"grub::git+file://{grub_bare}{tag_part}"'
    text, n_grub = grub_pat.subn(repl_grub, text, count=1)
    if n_grub != 1:
        raise SystemExit("ERROR: Could not rewrite grub.git source entry in PKGBUILD")
    print("    Rewrote grub.git source to local bundled mirror")

if os.path.isdir(gnulib_bare):
    gnulib_pat = re.compile(
        r'"git\+https://[^"\s]*/gnulib\.git(#[^"?]+)?(?:\?signed)?"'
    )
    def repl_gnulib(match):
        ref_part = match.group(1) or ""
        return f'"gnulib::git+file://{gnulib_bare}{ref_part}"'
    text, n_gnulib = gnulib_pat.subn(repl_gnulib, text, count=1)
    if n_gnulib != 1:
        raise SystemExit("ERROR: Could not rewrite gnulib.git source entry in PKGBUILD")
    print("    Rewrote gnulib.git source to local bundled mirror")

# 3. Inject our steamos-*.patch entries right before 'grub.default' in source=()
#    and their matching b2sums right before the final entry in b2sums=().
patch_source_lines = []
patch_b2sum_lines = []
for p in patch_paths:
    name = os.path.basename(p)
    with open(p, "rb") as pf:
        digest = hashlib.blake2b(pf.read(), digest_size=64).hexdigest()
    patch_source_lines.append(f"  '{name}'")
    patch_b2sum_lines.append(f"        '{digest}'")
    print(f"    Injected {name} (b2sum={digest[:16]}...)")

src_anchor = re.compile(r"^([ \t]*'grub\.default'[ \t]*)$", re.MULTILINE)
if not src_anchor.search(text):
    raise SystemExit("ERROR: Could not find 'grub.default' anchor in PKGBUILD source=()")
text = src_anchor.sub("\n".join(patch_source_lines) + "\n\\1", text, count=1)

b2_block_pat = re.compile(r"(b2sums=\([\s\S]*?)(\n[ \t]*'[0-9a-fA-F]{128}'\s*\))")
if not b2_block_pat.search(text):
    raise SystemExit("ERROR: Could not find closing b2sums=() entry in PKGBUILD")
text = b2_block_pat.sub(
    lambda m: m.group(1) + "\n" + "\n".join(patch_b2sum_lines) + m.group(2),
    text,
    count=1,
)

with open(pkgbuild_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(text)
PYEOF

echo "==> Validating patched PKGBUILD syntax and checksum array alignment..."
(
  cd "${PKG_DIR}"
  bash -n PKGBUILD
  # shellcheck disable=SC1091
  source PKGBUILD
  echo "    PKGBUILD pkgver  : ${epoch}:${pkgver}-${pkgrel}"
  echo "    PACKAGE_VERSION  : ${epoch}:${pkgver}-${pkgrel}${SHIMFIX_PKGREL_SUFFIX:+.${SHIMFIX_PKGREL_SUFFIX}}"
  echo "    source entries: ${#source[@]}, b2sums entries: ${#b2sums[@]}"
  if [[ "${#source[@]}" -ne "${#b2sums[@]}" ]]; then
    echo "ERROR: source/b2sums length mismatch!" >&2
    exit 1
  fi
)

FULL_PKGVER="$(bash -c "cd '${PKG_DIR}' && source PKGBUILD && echo \"\${epoch}:\${pkgver}-\${pkgrel}${SHIMFIX_PKGREL_SUFFIX:+.${SHIMFIX_PKGREL_SUFFIX}}\"")"

echo "==> Running makepkg to build patched SteamOS GRUB (x86_64-efi)..."
(
  cd "${PKG_DIR}"
  MAKEFLAGS="-j$(nproc)" \
  PKGEXT=".pkg.tar" \
  makepkg --skippgpcheck --noconfirm
)

PKG_ROOT="${PKG_DIR}/pkg/grub"
GRUB_MKIMAGE="${PKG_ROOT}/usr/lib/grub/grub-mkimage"
MOD_DIR="${PKG_ROOT}/usr/lib/grub/x86_64-efi"
FONT_FILE="${PKG_ROOT}/usr/share/grub/unicode.pf2"

for req in "${GRUB_MKIMAGE}" "${MOD_DIR}/kernel.img" "${MOD_DIR}/steamenv.mod" "${MOD_DIR}/linux.mod" "${FONT_FILE}"; do
  if [[ ! -e "${req}" ]]; then
    echo "ERROR: Expected build output missing: ${req}" >&2
    exit 1
  fi
done

echo "==> Loading embedded module list..."
mapfile -t EMBED_MODULES < <(grep -vE '^\s*(#|$)' "${REPO_ROOT}/config/embedded-modules.txt")
if [[ "${#EMBED_MODULES[@]}" -eq 0 ]]; then
  echo "ERROR: No modules listed in config/embedded-modules.txt" >&2
  exit 1
fi
for mod in "${EMBED_MODULES[@]}"; do
  if [[ ! -f "${MOD_DIR}/${mod}.mod" ]]; then
    echo "ERROR: Listed embedded module '${mod}' not found in ${MOD_DIR}" >&2
    exit 1
  fi
done
echo "    Verified ${#EMBED_MODULES[@]} embedded modules present."

echo "==> Packing early-grub.cfg and fonts/unicode.pf2 into memdisk..."
MEMDISK_DIR="${WORK_DIR}/memdisk"
mkdir -p "${MEMDISK_DIR}/fonts"
cp "${REPO_ROOT}/config/early-grub.cfg" "${MEMDISK_DIR}/grub.cfg"
cp "${FONT_FILE}" "${MEMDISK_DIR}/fonts/unicode.pf2"
MEMDISK_TAR="${WORK_DIR}/grub-memdisk.tar"
# Keep grub.cfg first so GRUB finds (memdisk)/grub.cfg at tar block 0.
tar --format=ustar --owner=0 --group=0 --numeric-owner \
  -cf "${MEMDISK_TAR}" -C "${MEMDISK_DIR}" grub.cfg fonts/unicode.pf2

RENDERED_SBAT="${WORK_DIR}/sbat.csv"
sed -e "s|%PKGVER%|${FULL_PKGVER}|g" "${REPO_ROOT}/config/sbat.csv" > "${RENDERED_SBAT}"
echo "==> Rendered SBAT metadata:"
cat "${RENDERED_SBAT}"

echo "==> Generating standalone fat grubx64.efi via patched grub-mkimage..."
"${GRUB_MKIMAGE}" \
  --directory="${MOD_DIR}" \
  --config="${REPO_ROOT}/config/bootstrap-grub.cfg" \
  --memdisk="${MEMDISK_TAR}" \
  --sbat="${RENDERED_SBAT}" \
  --format="x86_64-efi" \
  --output="${OUT_DIR}/grubx64.efi" \
  "${EMBED_MODULES[@]}"

echo "==> Packaging matching x86_64-efi modules (+ unicode.pf2) tarball..."
MOD_STAGE="${WORK_DIR}/modules-stage"
mkdir -p "${MOD_STAGE}/x86_64-efi" "${MOD_STAGE}/fonts"
cp -a "${MOD_DIR}/." "${MOD_STAGE}/x86_64-efi/"
if [[ -f "${FONT_FILE}" ]]; then
  cp "${FONT_FILE}" "${MOD_STAGE}/fonts/unicode.pf2"
fi

tar --sort=name --owner=0 --group=0 --numeric-owner \
  -czf "${OUT_DIR}/grub-x86_64-efi-modules.tar.gz" \
  -C "${MOD_STAGE}" x86_64-efi fonts

echo "==> Writing BUILD_MANIFEST.txt and SHA256SUMS..."
{
  echo "SteamOS-GrubShimFix Build Manifest"
  echo "=================================="
  echo "PACKAGE_VERSION       : ${FULL_PKGVER}"
  echo "STEAMOS_REPO_BRANCH   : ${STEAMOS_REPO_BRANCH}"
  echo "STEAMOS_GRUB_SRC_URL  : ${STEAMOS_GRUB_SRC_URL}"
  echo "STEAMOS_GRUB_SRC_SHA256: ${ACTUAL_SHA256}"
  echo "UPSTREAM_FIX_COMMIT   : 089d0567cee02464268cfc1c29830ab12dd17e68"
  echo "UPSTREAM_FIX_MR       : https://gitlab.freedesktop.org/gnu-grub/grub/-/merge_requests/16"
  echo "EMBEDDED_MODULE_COUNT : ${#EMBED_MODULES[@]}"
  echo "EMBEDDED_FONT         : (memdisk)/fonts/unicode.pf2 ($(stat -c '%s' "${FONT_FILE}") bytes)"
  echo "BUILD_DATE_UTC        : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo ""
  echo "SBAT Metadata:"
  cat "${RENDERED_SBAT}"
  echo ""
  echo "Embedded Modules:"
  printf '  %s\n' "${EMBED_MODULES[@]}"
} > "${OUT_DIR}/BUILD_MANIFEST.txt"

(
  cd "${OUT_DIR}"
  sha256sum grubx64.efi grub-x86_64-efi-modules.tar.gz BUILD_MANIFEST.txt > SHA256SUMS
)

echo "==> Build complete! Output files:"
ls -lh "${OUT_DIR}"
cat "${OUT_DIR}/SHA256SUMS"
