#!/usr/bin/env bash
# Build a Mu-Silicium checkout with an oneplus13tPkg board package derived from
# upstream paganiPkg (SM8750, 1216x2640), plus the OnePlus 13T iOS27 handoff
# patch. Called by the GitHub Actions workflow before `build firmware`.
#
# Usage: setup-uefi-oneplus13t.sh <mu-silicium-dir> <unixnu-framework-dir> <uefi-patch-file>
set -euo pipefail

MU="$1"
UNIXNU="$2"
UEFI_PATCH="${3:-}"

MU_REV="d4488516676cd082ff2e53ae65296f0756ead97d"

echo "== Mu-Silicium checkout: $MU =="
if [ ! -d "$MU/.git" ]; then
  git clone --filter=blob:none https://github.com/Project-Silicium/Mu-Silicium.git "$MU"
  git -C "$MU" fetch --depth 1 origin "$MU_REV"
  git -C "$MU" checkout --detach "$MU_REV"
fi

echo "== Derive oneplus13tPkg from paganiPkg =="
SRC="$MU/Platforms/OnePlus/paganiPkg"
DST="$MU/Platforms/OnePlus/oneplus13tPkg"
rm -rf "$DST"
cp -r "$SRC" "$DST"
# Rename the package files.
for f in "$DST"/pagani.*; do mv "$f" "${f/pagani/oneplus13t}"; done

# Patch the platform identity: pagani (OnePlus 13 / CPH2723) -> 13T (PKX110).
# Use Python for in-place rewrites: BSD sed (macOS runners) requires an extension
# argument after -i while GNU sed does not; Python is portable across both.
DSC="$DST/oneplus13t.dsc"
FDF="$DST/oneplus13t.fdf"
DB="$DST/DeviceBuild.py"
python3 - "$DSC" "$FDF" "$DB" <<'PY'
import sys, pathlib, re
dsc, fdf, db = (pathlib.Path(p) for p in sys.argv[1:4])
t = dsc.read_text()
t = re.sub(r'PLATFORM_NAME\s*=\s*pagani', 'PLATFORM_NAME                  = oneplus13t', t)
t = re.sub(r'OUTPUT_DIRECTORY\s*=\s*Build/paganiPkg', 'OUTPUT_DIRECTORY               = Build/oneplus13tPkg', t)
t = re.sub(r'FLASH_DEFINITION\s*=\s*paganiPkg/pagani\.fdf', 'FLASH_DEFINITION               = oneplus13tPkg/oneplus13t.fdf', t)
t = t.replace('paganiPkg/Library', 'oneplus13tPkg/Library')
t = t.replace('"13s"', '"13T"').replace('"pagani"', '"PKX110"')
t = t.replace('"CPH2723"', '"PKX110"').replace('"24875"', '"24821"')
dsc.write_text(t)
fdf.write_text(fdf.read_text().replace('paganiPkg', 'oneplus13tPkg'))
db.write_text(db.read_text().replace('"paganiPkg"', '"oneplus13tPkg"').replace("'pagani'", "'oneplus13t'"))
print("patched dsc/fdf/devicebuild")
PY

# Configs: copy pagani.toml -> oneplus13t.toml (board.toml [firmware] config = oneplus13t).
cp "$MU/Resources/Configs/pagani.toml" "$MU/Resources/Configs/oneplus13t.toml"

echo "== Init Mu-Silicium submodules =="
git -C "$MU" submodule update --init --depth 1 \
  Binaries Common/Mu Common/Mu_OEM_Sample \
  Silicon/Silicium/OpensslPkg/Library/OpensslLib/openssl

echo "== Apply the OnePlus 13T handoff patch (BootShim/SEC/PlatformBootManager) =="
if [ -n "$UEFI_PATCH" ] && [ -f "$UEFI_PATCH" ]; then
  git -C "$MU" apply --ignore-whitespace "$UEFI_PATCH" && echo "uefi patch applied" || { echo "::error::uefi patch failed to apply (CRLF vs LF mismatch is handled by --ignore-whitespace)"; exit 1; }
fi

# board.toml [firmware].patches applies Resources/MuPatches/OnePlus13T.patch to
# Mu_Basecore (edk2) for the build. The public Mu-Silicium checkout does not ship
# this file; it is the WARN-level DXE/BDS/PSCI trace from the framework patch.
# Stage it at the path firmware.py expects, before `build firmware` runs.
echo "== Stage Mu_Basecore DXE/BDS/PSCI trace patch (board.toml firmware.patches) =="
TRACE_PATCH="$UNIXNU/patches/mu-basecore-dxe-trace.patch"
if [ -f "$TRACE_PATCH" ]; then
  mkdir -p "$MU/Resources/MuPatches"
  cp "$TRACE_PATCH" "$MU/Resources/MuPatches/OnePlus13T.patch"
  echo "staged OnePlus13T.patch from $TRACE_PATCH"
else
  echo "WARNING: $TRACE_PATCH missing; board.toml firmware.patches would fail"
fi

echo "== Wire UniXNU + DarwinBoot modules into the board package =="
# DarwinBootPkg is a device-layer driver. The DSC references it as
# "DarwinBootPkg/Driver/DarwinBoot.inf", which EDK2 resolves against the first
# PACKAGES_PATH entry ({uefi} = mu-silicium root). Stage the real package there
# so resolution does not depend on the tree/ symlink layout.
DEVICE_DIR="$UNIXNU/device"
if [ -d "$DEVICE_DIR/drivers/PaganiDarwinBoot/DarwinBootPkg" ]; then
  rm -rf "$MU/DarwinBootPkg"
  cp -r "$DEVICE_DIR/drivers/PaganiDarwinBoot/DarwinBootPkg" "$MU/DarwinBootPkg"
  echo "staged DarwinBootPkg at $MU/DarwinBootPkg"
else
  echo "WARNING: device DarwinBootPkg not found at $DEVICE_DIR/drivers/PaganiDarwinBoot/DarwinBootPkg"
fi
# These are the standard uefi-sheng style hooks: add the four INF modules to the
# DSC/FV and the APRIORI/DXE include lists. Kept idempotent via grep guards.
python3 - "$DST" "$UNIXNU" <<'PY'
import sys, pathlib
dst = pathlib.Path(sys.argv[1]); root = pathlib.Path(sys.argv[2])
dsc = dst / "oneplus13t.dsc"; fdf = dst / "oneplus13t.fdf"
mods = [
    ("UniXNUPkg/Application/UniXNU/UniXNU.inf", "package/UniXNUPkg/Application/UniXNU/UniXNU.inf"),
    ("UniXNUPkg/Driver/UniXNUDxe/UniXNUDxe.inf", "package/UniXNUPkg/Driver/UniXNUDxe/UniXNUDxe.inf"),
    ("UniXNUPkg/Driver/UniXNURamDiskDxe/UniXNURamDiskDxe.inf", "package/UniXNUPkg/Driver/UniXNURamDiskDxe/UniXNURamDiskDxe.inf"),
    ("DarwinBootPkg/Driver/DarwinBoot.inf", "drivers/DarwinBoot/DarwinBoot.inf"),
]
def add(text, anchor, line):
    if line in text: return text
    return text.replace(anchor, anchor + "\n  " + line, 1)
d = dsc.read_text()
# UniXNU.inf consumes the custom class UniXNULib. Its implementation lives in
# UniXNUPkg/Library/UniXNULib; without a [LibraryClasses] mapping EDK2 raises
# error 4000 (instance of library class not found). The path is EDK2-relative
# to the tree/package PACKAGES_PATH root, same as the UniXNUPkg modules below.
for libline in ["UniXNULib|UniXNUPkg/Library/UniXNULib/UniXNULib.inf"]:
    d = add(d, "[LibraryClasses]", libline)
for inf, _ in mods:
    # EDK2 [Components] entries are bare INF paths; the parser treats the whole
    # line as the module path, so an "INF " prefix becomes part of the filename
    # and triggers error 000E. Only FDF [FV] sections use the "INF " keyword.
    d = add(d, "[Components]", inf)
dsc.write_text(d)
f = fdf.read_text()
for inf, _ in mods:
    f = add(f, "[FVMAIN_COMPACT]", "INF " + inf)
fdf.write_text(f)
print("wired", len(mods), "modules")
PY

echo "== oneplus13tPkg ready at $DST =="
ls "$DST"
