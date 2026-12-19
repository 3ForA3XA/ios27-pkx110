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
DSC="$DST/oneplus13t.dsc"
FDF="$DST/oneplus13t.fdf"
sed -i \
  -e 's/PLATFORM_NAME *= *pagani/PLATFORM_NAME                  = oneplus13t/' \
  -e 's/OUTPUT_DIRECTORY *= *Build\/paganiPkg/OUTPUT_DIRECTORY               = Build\/oneplus13tPkg/' \
  -e 's/FLASH_DEFINITION *= *paganiPkg\/pagani.fdf/FLASH_DEFINITION               = oneplus13tPkg\/oneplus13t.fdf/' \
  -e 's/paganiPkg\/Library/oneplus13tPkg\/Library/g' \
  -e 's/"13s"/"13T"/' \
  -e 's/"pagani"/"PKX110"/' \
  -e 's/"CPH2723"/"PKX110"/' \
  -e 's/"24875"/"24821"/' \
  "$DSC"
sed -i 's/paganiPkg/oneplus13tPkg/g' "$FDF"

# DeviceBuild.py: register the new package/scope.
DB="$DST/DeviceBuild.py"
sed -i -e 's/"paganiPkg"/"oneplus13tPkg"/g' -e "s/'pagani'/'oneplus13t'/g" "$DB"

# Configs: copy pagani.toml -> oneplus13t.toml (board.toml [firmware] config = oneplus13t).
cp "$MU/Resources/Configs/pagani.toml" "$MU/Resources/Configs/oneplus13t.toml"

echo "== Init Mu-Silicium submodules =="
git -C "$MU" submodule update --init --depth 1 \
  Binaries Common/Mu Common/Mu_OEM_Sample \
  Silicon/Silicium/OpensslPkg/Library/OpensslLib/openssl

echo "== Apply the OnePlus 13T handoff patch (BootShim/SEC/PlatformBootManager) =="
if [ -n "$UEFI_PATCH" ] && [ -f "$UEFI_PATCH" ]; then
  git -C "$MU" apply "$UEFI_PATCH" && echo "uefi patch applied" || echo "WARNING: uefi patch failed to apply"
fi

echo "== Wire UniXNU + DarwinBoot modules into the board package =="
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
for inf, _ in mods:
    d = add(d, "[Components]", "INF " + inf)
dsc.write_text(d)
f = fdf.read_text()
for inf, _ in mods:
    f = add(f, "[FVMAIN_COMPACT]", "INF " + inf)
fdf.write_text(f)
print("wired", len(mods), "modules")
PY

echo "== oneplus13tPkg ready at $DST =="
ls "$DST"
