#!/usr/bin/env bash
set -euo pipefail

# Automated structural & symbol verification of built SteamOS-GrubShimFix artifacts.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${1:-${REPO_ROOT}/dist}"

EFI_BIN="${OUT_DIR}/grubx64.efi"
MOD_TAR="${OUT_DIR}/grub-x86_64-efi-modules.tar.gz"
SUMS_FILE="${OUT_DIR}/SHA256SUMS"

fail() {
  echo "VERIFY FAIL: $*" >&2
  exit 1
}

pass() {
  echo "  [OK] $*"
}

echo "==> Verifying artifacts in ${OUT_DIR}"

[[ -f "${EFI_BIN}" ]] || fail "Missing ${EFI_BIN}"
[[ -f "${MOD_TAR}" ]] || fail "Missing ${MOD_TAR}"
[[ -f "${SUMS_FILE}" ]] || fail "Missing ${SUMS_FILE}"

# 1. Verify SHA256SUMS
(cd "${OUT_DIR}" && sha256sum -c SHA256SUMS)
pass "SHA256SUMS validated"

# 2. Verify grubx64.efi size & PE32+ EFI application header
EFI_SIZE="$(stat -c '%s' "${EFI_BIN}")"
echo "    grubx64.efi size: ${EFI_SIZE} bytes"
(( EFI_SIZE > 2000000 )) || fail "grubx64.efi unexpectedly small (${EFI_SIZE} bytes)"
(( EFI_SIZE < 8388608 )) || fail "grubx64.efi unexpectedly large (${EFI_SIZE} bytes)"

FILE_DESC="$(file -b "${EFI_BIN}")"
echo "    file(1): ${FILE_DESC}"
[[ "${FILE_DESC}" == *"PE32+"* && "${FILE_DESC}" == *"x86-64"* ]] || \
  fail "grubx64.efi is not a PE32+ x86-64 executable: ${FILE_DESC}"
pass "grubx64.efi is a valid PE32+ x86-64 EFI binary"

# 3. Verify .sbat section in grubx64.efi
OBJDUMP_HDR="$(objdump -h "${EFI_BIN}")"
echo "${OBJDUMP_HDR}" | grep -q '\.sbat' || fail ".sbat section missing from grubx64.efi"

SBAT_TMP="$(mktemp -d)"
trap 'rm -rf "${SBAT_TMP}"' EXIT
objcopy -O binary --only-section=.sbat "${EFI_BIN}" "${SBAT_TMP}/sbat.bin"
SBAT_CONTENT="$(tr -d '\000' < "${SBAT_TMP}/sbat.bin")"
echo "    Embedded .sbat:"
printf '%s\n' "${SBAT_CONTENT}" | sed 's/^/      /'
grep -q '^sbat,1,' <<< "${SBAT_CONTENT}" || fail ".sbat missing sbat,1 header"
grep -q '^grub,6,' <<< "${SBAT_CONTENT}" || fail ".sbat missing grub,6 entry"
grep -q '^grub\.steamos-shimfix,1,' <<< "${SBAT_CONTENT}" || fail ".sbat missing grub.steamos-shimfix entry"
pass ".sbat section verified"

# 4. Verify embedded early-config & core strings inside grubx64.efi
grep -aqF 'normal (memdisk)/grub.cfg' "${EFI_BIN}" || \
  fail "grubx64.efi missing bootstrap config 'normal (memdisk)/grub.cfg'"
grep -aqF 'set prefix=$cmdpath' "${EFI_BIN}" || \
  fail "grubx64.efi missing early config 'set prefix=\$cmdpath'"
grep -aqF 'configfile "$cmdpath/grub.cfg"' "${EFI_BIN}" || \
  fail "grubx64.efi missing early config 'configfile \"\$cmdpath/grub.cfg\"'"
pass "Embedded bootstrap and memdisk early-config verified"

# Verify shim fix & steamenv strings inside grubx64.efi (x86_64-efi modules/kernel are uncompressed)
grep -aqF 'grub_efi_get_secureboot_real' "${EFI_BIN}" || \
  fail "grubx64.efi missing upstream fix symbol 'grub_efi_get_secureboot_real'"
grep -aqF 'MokSBState check enabled in GRUB:' "${EFI_BIN}" || \
  fail "grubx64.efi missing upstream fix debug string 'MokSBState check enabled in GRUB:'"
grep -aqF 'steamenv_init' "${EFI_BIN}" || \
  fail "grubx64.efi missing embedded SteamOS steamenv_init command"
grep -aqF 'steamenv_boot' "${EFI_BIN}" || \
  fail "grubx64.efi missing embedded SteamOS steamenv_boot command"
pass "grubx64.efi contains both upstream shim fix (089d0567) and embedded steamenv module"

# 5. Extract and verify modules tarball
tar -xzf "${MOD_TAR}" -C "${SBAT_TMP}"

for req in \
  "x86_64-efi/kernel.img" \
  "x86_64-efi/steamenv.mod" \
  "x86_64-efi/linux.mod" \
  "x86_64-efi/search_part_uuid.mod" \
  "x86_64-efi/moddep.lst" \
  "fonts/unicode.pf2"; do
  [[ -f "${SBAT_TMP}/${req}" ]] || fail "Modules tarball missing ${req}"
done
pass "Core files present in grub-x86_64-efi-modules.tar.gz"

# Verify embedded memdisk tar inside grubx64.efi contains exact grub.cfg and fonts/unicode.pf2
python3 - "${EFI_BIN}" "${REPO_ROOT}/config/early-grub.cfg" "${SBAT_TMP}/fonts/unicode.pf2" <<'PYEOF'
import io
import sys
import tarfile

efi_path, expected_cfg_path, expected_font_path = sys.argv[1:4]
with open(efi_path, "rb") as f:
    efi = f.read()

# Locate embedded ustar memdisk beginning with grub.cfg
needle = b"grub.cfg\x00"
start = 0
tar_offset = None
while True:
    idx = efi.find(needle, start)
    if idx == -1:
        break
    if idx + 263 <= len(efi) and efi[idx + 257 : idx + 263] == b"ustar\x00":
        tar_offset = idx
        break
    start = idx + 1

if tar_offset is None:
    raise SystemExit("VERIFY FAIL: Could not locate embedded ustar memdisk in grubx64.efi")

with tarfile.open(fileobj=io.BytesIO(efi[tar_offset:]), mode="r:") as tf:
    names = tf.getnames()
    if names != ["grub.cfg", "fonts/unicode.pf2"]:
        raise SystemExit(f"VERIFY FAIL: Unexpected memdisk entries: {names}")
    cfg_data = tf.extractfile("grub.cfg").read()
    font_data = tf.extractfile("fonts/unicode.pf2").read()

with open(expected_cfg_path, "rb") as f:
    if cfg_data != f.read():
        raise SystemExit("VERIFY FAIL: Embedded memdisk grub.cfg mismatch")

with open(expected_font_path, "rb") as f:
    expected_font = f.read()

if not font_data.startswith(b"FILE") or b"PFF2" not in font_data[:16]:
    raise SystemExit("VERIFY FAIL: Embedded fonts/unicode.pf2 missing PFF2 magic")
if font_data != expected_font:
    raise SystemExit("VERIFY FAIL: Embedded fonts/unicode.pf2 does not match built unicode.pf2")

print(f"    Embedded memdisk verified at offset {tar_offset}: {names} (unicode.pf2={len(font_data)} bytes)")
PYEOF
pass "Embedded memdisk grub.cfg and fonts/unicode.pf2 verified byte-for-byte"

# Verify every listed embedded module also exists in the tarball
mapfile -t EMBED_MODULES < <(grep -vE '^\s*(#|$)' "${REPO_ROOT}/config/embedded-modules.txt")
for mod in "${EMBED_MODULES[@]}"; do
  [[ -f "${SBAT_TMP}/x86_64-efi/${mod}.mod" ]] || \
    fail "Modules tarball missing x86_64-efi/${mod}.mod"
done
pass "All ${#EMBED_MODULES[@]} embedded modules present in modules tarball"

# Verify kernel.img symbols directly (ELF symbol table / strings)
KERNEL_IMG="${SBAT_TMP}/x86_64-efi/kernel.img"
grep -aqF 'grub_efi_get_secureboot_real' "${KERNEL_IMG}" || \
  fail "kernel.img missing grub_efi_get_secureboot_real"
grep -aqF 'MokSBState check enabled in GRUB:' "${KERNEL_IMG}" || \
  fail "kernel.img missing 'MokSBState check enabled in GRUB:'"
grep -aqF 'grub_is_using_legacy_shim_lock_protocol' "${KERNEL_IMG}" || \
  fail "kernel.img missing grub_is_using_legacy_shim_lock_protocol"
pass "kernel.img shim-fix symbols verified"

# Verify linux.mod was compiled against patched sb.h (links grub_efi_get_secureboot_real, not old grub_efi_get_secureboot)
LINUX_SYMS="$(nm -u "${SBAT_TMP}/x86_64-efi/linux.mod" 2>/dev/null || readelf -Ws "${SBAT_TMP}/x86_64-efi/linux.mod")"
echo "${LINUX_SYMS}" | grep -q 'grub_efi_get_secureboot_real' || \
  fail "linux.mod does not reference patched grub_efi_get_secureboot_real"
if echo "${LINUX_SYMS}" | grep -qE '\bgrub_efi_get_secureboot\b'; then
  fail "linux.mod unexpectedly still references unpatched grub_efi_get_secureboot"
fi
pass "linux.mod ABI matches patched kernel.img (grub_efi_get_secureboot_real)"

echo "==> ALL ARTIFACT VERIFICATIONS PASSED"
