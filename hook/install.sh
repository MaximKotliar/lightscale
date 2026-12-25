#!/bin/bash
# Developer-only install or removal for one game in one CrossOver bottle.
# Use the Lightscale app for app-managed installs.
#
#   B=~/"Library/Application Support/CrossOver/Bottles/Steam"   # CrossOver's default (CXPatcher: ~/CXPBottles/Steam)
#   hook/install.sh --bottle "$B" --game-dir "$B/drive_c/…/The Witcher 3/bin/x64_dx12" \
#                   --exe witcher3.exe --proxy dinput8
#   hook/install.sh --uninstall (same arguments)
#
# What it changes (uninstall removes bottle/game entries, but leaves shared files):
#   1. ~/Library/Application Support/Lightscale/wine/x86_64-windows/  lsfghook.dll, lsfghook.so,
#      liblsfgbridge.dylib (the LSFG engine; shaders come from your Lossless.dll at runtime)
#   2. <bottle>/cxbottle.conf   [Wine] "LibPath" adds that folder to Wine's builtin DLL search path
#                               (backup: cxbottle.conf.lsfg-backup)
#   3. <bottle>/drive_c/windows/system32/lsfghook.dll   Wine placeholder for the builtin
#   4. <game-dir>/<proxy>.dll   forwarding proxy that loads lsfghook.dll into the game
#   5. registry: HKCU\Software\Wine\AppDefaults\<exe>\DllOverrides <proxy> = native,builtin
# Nothing inside CrossOver.app is modified.
set -euo pipefail

# CrossOver: $CX, ~/Applications, /Applications, or wherever Spotlight finds it (renamed or moved copies)
if [ -z "${CX:-}" ]; then
    for app in "$HOME/Applications/CrossOver.app" /Applications/CrossOver.app \
               $(mdfind "kMDItemCFBundleIdentifier == 'com.codeweavers.CrossOver'" 2>/dev/null | tr '\n' ' '); do
        [ -x "$app/Contents/SharedSupport/CrossOver/bin/wine" ] && CX="$app/Contents/SharedSupport/CrossOver" && break
    done
fi
[ -n "${CX:-}" ] && [ -x "$CX/bin/wine" ] || { echo "CrossOver not found (set CX=/path/CrossOver.app/Contents/SharedSupport/CrossOver)" >&2; exit 1; }
BUILD=$(cd "$(dirname "$0")" && pwd)/build
ROOT="$HOME/Library/Application Support/Lightscale"
# Older bottles' LibPath still names lsfg-metal. Preflight the payload that a move would retain.
LEGACY="$HOME/Library/Application Support/lsfg-metal"
existing_root="$ROOT"
if [ -d "$LEGACY" ] && [ ! -L "$LEGACY" ] && [ ! -e "$ROOT" ]; then existing_root="$LEGACY"; fi
migrate_legacy() {
    if [ "$existing_root" = "$LEGACY" ]; then mv "$LEGACY" "$ROOT" && ln -s "$ROOT" "$LEGACY"; fi
}
BEGIN=";; lsfg-metal: begin" END=";; lsfg-metal: end"

uninstall=0 bottle="" game_dir="" exe="" proxy=""
while [ $# -gt 0 ]; do
    case $1 in
        --uninstall) uninstall=1 ;;
        --bottle) bottle=${2%/}; shift ;;
        --game-dir) game_dir=${2%/}; shift ;;
        --exe) exe=$2; shift ;;
        --proxy) proxy=$2; shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
[ -f "$bottle/cxbottle.conf" ] && [ -d "$game_dir" ] && [ -n "$exe" ] && [ -n "$proxy" ] || {
    echo "usage: $0 [--uninstall] --bottle DIR --game-dir DIR --exe NAME.exe --proxy dinput8|version|winmm" >&2; exit 2; }

conf="$bottle/cxbottle.conf"
placeholder="$bottle/drive_c/windows/system32/lsfghook.dll"
key="HKCU\\Software\\Wine\\AppDefaults\\$exe\\DllOverrides"
# The proxy stores "lsfghook.dll" as UTF-16, so match it byte by byte.
is_our_proxy() { [ -f "$1" ] && LC_ALL=C grep -qa 'l.s.f.g.h.o.o.k...d.l.l' "$1"; }
# Checks or edits our marked [Wine] LibPath block.
edit_conf() {
    python3 -I - "$1" "$conf" "$BEGIN" "$END" "${CX_ROOT_LIBPATH:-}" <<'PY'
import sys
mode, path, begin, end, libpath = sys.argv[1:]
text = open(path).read()
if mode == "remove":
    lines = text.split("\n")
    if begin in lines:
        i, j = lines.index(begin), lines.index(end)
        del lines[i:j + 1]
    open(path, "w").write("\n".join(lines))
    sys.exit()
entry = '"LibPath" = "' + libpath + '"'
if mode == "stale":
    lines = text.splitlines()
    blocks = ([begin, entry, end], [begin, "[Wine]", entry, end])
    print(any(lines[i:i + len(b)] == b for b in blocks for i in range(len(lines))))
    sys.exit()
lines = text.split("\n")
if "[Wine]" in lines:
    i = lines.index("[Wine]")
    lines[i + 1:i + 1] = [begin, entry, end]
    text = "\n".join(lines)
else:
    if not text.endswith("\n"): text += "\n"
    text += "\n".join([begin, "[Wine]", entry, end]) + "\n"
open(path, "w").write(text)
PY
}
wine_reg() { CX_BOTTLE_PATH=$(dirname "$bottle") "$CX/bin/wine" --bottle "$(basename "$bottle")" --wait-children reg "$@" >/dev/null 2>&1; }

refuse() { echo "$1" >&2; exit 1; }

for root in "$ROOT" "$LEGACY"; do
    [[ ! -e "$root/hook.version" && ! -L "$root/hook.version" ]] ||
        refuse "$root is app-managed (hook.version). Use the Lightscale app to install, repair, or remove the hook; do not remove the marker."
done

if [ $uninstall = 1 ]; then
    migrate_legacy
    if is_our_proxy "$game_dir/$proxy.dll"; then
        rm "$game_dir/$proxy.dll"; echo "removed $game_dir/$proxy.dll"
    fi
    wine_reg delete "$key" /v "$proxy" /f && echo "removed DLL override for $exe"
    rm -f "$placeholder"
    if grep -q "$BEGIN" "$conf"; then edit_conf remove; echo "removed LibPath from $conf"; fi
    echo "uninstalled. ($ROOT is left in place; delete it when no bottle uses it.)"
    exit 0
fi

# Only the exact block generated by the old installer is safe to identify as stale.
if [ -d "$ROOT" ] && [ -d "$LEGACY" ] && [ ! "$ROOT" -ef "$LEGACY" ]; then
    stale=$(CX_ROOT_LIBPATH="\${CX_ROOT}/lib:$LEGACY" edit_conf stale)
    [ "$stale" != True ] ||
        refuse "$conf points to the separate legacy folder $LEGACY. Review the two unmanaged folders, then update the marked LibPath to $ROOT before retrying; do not delete either folder without checking its contents."
fi

require_universal() {
    local file=$1 archs
    [ -f "$file" ] && archs=$(lipo -archs "$file" 2>/dev/null) &&
        [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] ||
        refuse "$file is missing or does not contain both arm64 and x86_64 Mach-O slices. Rebuild with hook/build.sh."
}

scaling=liblssbridge.dylib
retained_scaling="$existing_root/wine/x86_64-windows/$scaling"
copy_files=(lsfghook.dll lsfghook.so liblsfgbridge.dylib)
if [ -e "$BUILD/$scaling" ] || [ -L "$BUILD/$scaling" ]; then
    copy_files+=("$scaling")
elif [ -e "$retained_scaling" ] || [ -L "$retained_scaling" ]; then
    require_universal "$retained_scaling"
fi
for name in "${copy_files[@]:1}"; do
    [ ! -L "$BUILD/$name" ] ||
        refuse "$BUILD/$name is a symbolic link. Rebuild with hook/build.sh to install regular native files."
    require_universal "$BUILD/$name"
done

for name in "${copy_files[@]}"; do
    destination="$existing_root/wine/x86_64-windows/$name"
    [ ! -L "$destination" ] ||
        refuse "$destination is a symbolic link. Remove the link from the unmanaged install before retrying; use the Lightscale app to repair app-managed files."
done
if [ -e "$game_dir/$proxy.dll" ] && ! is_our_proxy "$game_dir/$proxy.dll"; then
    echo "$game_dir/$proxy.dll already exists (another mod?). Not touching it." >&2; exit 1
fi

if ! grep -q "$BEGIN" "$conf" && grep -qE '^"LibPath"' "$conf"; then
    refuse "$conf already sets LibPath; add \"$ROOT\" to it by hand."
fi

migrate_legacy
mkdir -p "$ROOT/wine/x86_64-windows"
for name in "${copy_files[@]}"; do
    cp "$BUILD/$name" "$ROOT/wine/x86_64-windows/"
done
mkdir -p "$ROOT/nss" && cp "$BUILD/nss.metallib" "$BUILD"/NSSWeights/* "$ROOT/nss/"   # NSS kernels, and Arm's weights with their license files
if [ -d "$BUILD/baked" ]; then rm -rf "$ROOT/wine/x86_64-windows/baked"; cp -R "$BUILD/baked" "$ROOT/wine/x86_64-windows/baked"; fi
echo "installed hook to $ROOT"

if ! grep -q "$BEGIN" "$conf"; then
    cp "$conf" "$conf.lsfg-backup"
    CX_ROOT_LIBPATH="\${CX_ROOT}/lib:$ROOT" edit_conf add
    echo "added LibPath to $conf (backup: cxbottle.conf.lsfg-backup)"
fi

cp "$BUILD/lsfghook.placeholder.dll" "$placeholder"
cp "$BUILD/$proxy.dll" "$game_dir/$proxy.dll"
wine_reg add "$key" /v "$proxy" /d native,builtin /f
echo "installed $proxy.dll proxy for $exe; log: ~/Library/Logs/Lightscale.log"
