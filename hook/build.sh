#!/bin/bash
# Builds the CrossOver hook: Windows PE side (clang + lld-link, no SDK) and
# universal macOS side (native ARM64 Wine or x86_64 Wine under Rosetta).
set -euo pipefail
cd "$(dirname "$0")"
LLVM=${LLVM:-/opt/homebrew/opt/llvm/bin}
LLD=${LLD:-/opt/homebrew/opt/lld@21/bin}
OUT=${OUT:-build}
mkdir -p "$OUT/obj"

for lib in kernel32 ntdll; do
    "$LLVM/llvm-dlltool" -m i386:x86-64 -d "pe/$lib.def" -l "$OUT/obj/$lib.lib"
done
CFLAGS=(--target=x86_64-pc-windows-msvc -O2 -ffreestanding -fno-stack-protector -mno-stack-arg-probe -Wall -Wextra)
"$LLVM/clang" "${CFLAGS[@]}" -c pe/lsfghook.c -o "$OUT/obj/lsfghook.obj"
"$LLVM/clang" "${CFLAGS[@]}" -c pe/lsfgtest.c -o "$OUT/obj/lsfgtest.obj"
"$LLVM/clang" "${CFLAGS[@]}" -c pe/vertest.c -o "$OUT/obj/vertest.obj"
for proxy in version dinput8 winmm; do
    python3 -I pe/gen_proxy.py $proxy "$OUT/obj/$proxy.c"
    "$LLVM/clang" "${CFLAGS[@]}" -Ipe -c "$OUT/obj/$proxy.c" -o "$OUT/obj/$proxy.obj"
done
"$LLD/lld-link" /nologo /dll /nodefaultlib /entry:DllMain /out:"$OUT/lsfghook.dll" \
    "$OUT/obj/lsfghook.obj" "$OUT/obj/kernel32.lib" "$OUT/obj/ntdll.lib"
for proxy in version dinput8 winmm; do
    "$LLD/lld-link" /nologo /dll /nodefaultlib /entry:DllMain /out:"$OUT/$proxy.dll" \
        "$OUT/obj/$proxy.obj" "$OUT/obj/kernel32.lib"
done
rm -f "$OUT"/*.lib
"$LLD/lld-link" /nologo /nodefaultlib /entry:start /subsystem:console /out:"$OUT/lsfgtest.exe" \
    "$OUT/obj/lsfgtest.obj" "$OUT/obj/kernel32.lib"

"$LLD/lld-link" /nologo /nodefaultlib /entry:start /subsystem:console /out:"$OUT/vertest.exe" \
    "$OUT/obj/vertest.obj" "$OUT/obj/kernel32.lib"

# Mark lsfghook.dll as a Wine builtin: "Wine builtin DLL" right after the DOS header.
printf 'Wine builtin DLL\0' | dd of="$OUT/lsfghook.dll" bs=1 seek=64 conv=notrunc status=none
# ...and a placeholder copy for the bottle's system32, which makes Wine look up the real one.
cp "$OUT/lsfghook.dll" "$OUT/lsfghook.placeholder.dll"
printf 'Wine placeholder DLL\0' | dd of="$OUT/lsfghook.placeholder.dll" bs=1 seek=64 conv=notrunc status=none

# NSS upscaler: the NSSMetal library from vendor/nss-metal, compiled into the hook, and its kernels.
NSS=${NSS_METAL:-../vendor/nss-metal}
# In-game HUD: Dear ImGui (vendor/imgui, MIT) and its Metal backend, compiled in as C++.
IMGUI=${IMGUI:-../vendor/imgui}
HUD_SRC=(unix/lsfg_hud.mm "$IMGUI/backends/imgui_impl_metal.mm" "$IMGUI/imgui.cpp" "$IMGUI/imgui_draw.cpp"
         "$IMGUI/imgui_tables.cpp" "$IMGUI/imgui_widgets.cpp")
ARCHES=(-arch x86_64 -arch arm64)
HUD_OBJ=()
for src in "${HUD_SRC[@]}"; do
    obj="$OUT/obj/$(basename "$src").o"
    clang++ "${ARCHES[@]}" -std=c++17 -O2 -fobjc-arc -mmacosx-version-min=14.0 -I"$IMGUI" -c "$src" -o "$obj"
    HUD_OBJ+=("$obj")
done
clang "${ARCHES[@]}" -dynamiclib -O2 -Wall -fobjc-arc -mmacosx-version-min=14.0 -Wno-unguarded-availability-new \
    -I"$NSS/Sources/NSSMetal/include" \
    -framework AppKit -framework Foundation -framework Metal -framework MetalFX -framework QuartzCore -framework IOKit \
    -framework ImageIO -framework UniformTypeIdentifiers -lc++ \
    -o "$OUT/lsfghook.so" unix/lsfghook_unix.m "$NSS/Sources/NSSMetal/NSSUpscaler.m" "${HUD_OBJ[@]}"
"$NSS/scripts/build-metallib.sh" "$OUT/nss.metallib"
# Arm's NSS weights with their license, notices and acceptable-use terms (the app installs them next to the kernels)
rm -rf "$OUT/NSSWeights" && cp -R "$NSS/Sources/NSSMetal/Weights" "$OUT/NSSWeights"
codesign -s - -f "$OUT/lsfghook.so" 2>/dev/null

# SwiftPM's native build system honors --arch for the single-slice builds.
build_bridge() {
    local package=$1 product=$2 output=$3 arch bin
    local slices=()
    for arch in x86_64 arm64; do
        local args=(--package-path "$package" --build-system native -c release --arch "$arch" --product "$product")
        swift build "${args[@]}" >/dev/null
        bin=$(swift build "${args[@]}" --show-bin-path)
        lipo "$bin/lib$product.dylib" -verify_arch "$arch"
        slices+=("$bin/lib$product.dylib")
    done
    lipo -create "${slices[@]}" -output "$output"
    codesign -s - -f "$output" 2>/dev/null
}

build_bridge "${LSFG_METAL:-../vendor/lsfg-metal}" LSFGBridge "$OUT/liblsfgbridge.dylib"
build_bridge "${LSS_METAL:-../vendor/lss-metal}" LSSBridge "$OUT/liblssbridge.dylib"
echo "built: $(ls "$OUT" | grep -v obj | tr '\n' ' ')"
