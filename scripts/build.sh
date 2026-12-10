#!/usr/bin/env bash
# Build one architecture of the DroidVM GPU driver.
#   ARCH=arm64   : kernel driver + native ARM64 user-mode drivers
# Output goes to $OUT/$ARCH (default ./out/arm64).
# Needs: llvm-mingw in PATH, $WINSDK prepared by setup-winsdk.sh,
# rust nightly with rust-src, clang (as clang-cl), meson, ninja, cmake,
# glslangValidator, cbindgen.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/versions.env"
ARCH=${ARCH:-arm64}
SRC=${SRC:-$ROOT/src}
WINSDK=${WINSDK:-$ROOT/winsdk}
OUT=${OUT:-$ROOT/out}/$ARCH
JOBS=${JOBS:-$(nproc)}
mkdir -p "$OUT"

case $ARCH in
  arm64)   PREFIX=aarch64-w64-mingw32; CROSS=aarch64; TAG=arm64 ;;
  arm64ec) PREFIX=arm64ec-w64-mingw32; CROSS=arm64ec; TAG=arm64ec ;;
  x86)     PREFIX=i686-w64-mingw32;    CROSS=i686;    TAG=x86 ;;
  *) echo "unknown ARCH=$ARCH"; exit 1 ;;
esac
CROSSFILE=$ROOT/cross/$CROSS.ini
SDKINC=$WINSDK/sdk/Include/$SDKVER
# resolve via llvm-mingw clang itself (PATH may hold ccache wrappers)
MINGWINC=$($PREFIX-clang -print-resource-dir | sed "s#/lib/clang/.*##")/generic-w64-mingw32/include

step() { echo "::group::$ARCH: $*"; }
endstep() { echo "::endgroup::"; }

ddk_headers() { # dir
  python3 "$ROOT/scripts/collect-ddk-headers.py" "$1" "$MINGWINC" "$SDKINC/um" "$SDKINC/shared" \
    -- d3d10umddi.h d3d12umddi.h d3dumddi.h d3dkmthk.h
}

# ---------------------------------------------------------------- KMD
if [ "$ARCH" = arm64 ]; then
  step "kernel driver (Rust)"
  K=$SRC/virtio-drivers-windows-rs
  cp "$WINSDK/ewdk.env" "$K/ewdk.env"
  # Build VirtIO-Media WDM driver (KMDF, /ENTRY:FxDriverEntry in media-wdm/build.rs)
  # BEFORE rewriting [target.aarch64-pc-windows-msvc] with gpu-wddm's /ENTRY:driver_entry.
  if [ -f "$K/media-wdm/Cargo.toml" ]; then
    (cd "$K" && cargo build --release --package virtio-media-wdm --target aarch64-pc-windows-msvc)
    cp "$K/target/aarch64-pc-windows-msvc/release/virtio_media_wdm.dll" "$OUT/virtio_media.sys"
    cp "$K/media-wdm/virtio_media.inf" "$OUT/virtio_media.inf"
  fi
  # Rewrite [target.aarch64-pc-windows-msvc] with gpu-wddm's kernel linker flags.
  python3 - "$K/.cargo/config.toml" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
s = re.sub(r'\[target\.aarch64-pc-windows-msvc\].*?\n\]\n?', '', s, flags=re.S)
m = re.search(r'\[target\.x86_64-pc-windows-msvc\].*?\n\]\n', s, re.S)
s = s.replace('target = "x86_64-pc-windows-msvc"', 'target = "aarch64-pc-windows-msvc"')
s = s.replace(m.group(0), m.group(0) + "\n" + m.group(0).replace("x86_64", "aarch64"))
open(p, "w").write(s)
PY
  mkdir -p "$OUT/include"
  cbindgen --config "$K/gpu-wddm/cbindgen.toml" "$K/gpu-wddm/src/uapi.rs" > "$OUT/include/virtio_wddm_uapi.h"
  (cd "$K" && cargo build --release --package virtio-gpu-wddm-rs --target aarch64-pc-windows-msvc)
  cp "$K/target/aarch64-pc-windows-msvc/release/virtio_gpu_wddm_rs.dll" "$OUT/virtio_wddm_rs.sys"
  cp "$K/target/aarch64-pc-windows-msvc/release/virtio_gpu_wddm_rs.pdb" "$OUT/" 2>/dev/null || true
  # Diagnostic variant: records bring-up checkpoints under
  # HKLM\SYSTEM\CurrentControlSet\Services\VirtioGpu\Parameters\Bringup
  (cd "$K" && cargo build --release --package virtio-gpu-wddm-rs --target aarch64-pc-windows-msvc \
     --features bringup-diagnostics --target-dir target-diag)
  cp "$K/target-diag/aarch64-pc-windows-msvc/release/virtio_gpu_wddm_rs.dll" "$OUT/virtio_wddm_rs_diag.sys"
  endstep
fi
UAPI=$(dirname "$OUT")/arm64/include/virtio_wddm_uapi.h

# ---------------------------------------------------------------- D3D11
step "dx11um_virtio.dll (DXVK)"
D11=$SRC/virtio-d3d11
ddk_headers "$D11/include/winddk" >/dev/null
# UMDs use their own uapi header (include/virtio_wddm_uapi.h). The KMD parses
# the newer ReuseBlob/Primary allocation extensions by private-data size
# (+12/+32 bytes, adapter.rs), so the two headers are intentionally not synced.
if [ "$ARCH" = arm64 ]; then
  LTO="-flto -O3 -DNDEBUG -march=armv8.2-a+fp16+dotprod+rcpc"
elif [ "$ARCH" = arm64ec ]; then
  LTO="-O3 -DNDEBUG -march=armv8.2-a+fp16+dotprod+rcpc"
else
  LTO="-O3 -DNDEBUG"
fi
make -C "$D11" -j"$JOBS" PREFIX=$PREFIX BUILD_DIR=build-$TAG LTO="$LTO"
cp "$D11/build-$TAG/dist/dx11um_virtio.dll" "$OUT/"
if [ "$ARCH" != arm64ec ] && [ -f "$D11/mft/droidvm_mft_encoder.c" ]; then
  MFT_CFLAGS="-O2 -std=c99 -Wall -Wextra -Wno-unused-parameter -D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00 -fno-strict-aliasing -DVMEDIA_CLIENT_STATIC"
  MFT_SRCS="$D11/mft/droidvm_mft_log.c $D11/mft/droidvm_mft_encoder.c $D11/mft/droidvm_mft_class.c $D11/mft/droidvm_mft_reg.c $D11/vmedia_client.c"
  MFT_LIBS="-lmfplat -lmfuuid -lole32 -luuid -ladvapi32"
  $PREFIX-clang -shared -o "$OUT/mft_h264_encoder_$TAG.dll" $MFT_CFLAGS -DMFT_BUILD_MODE=encoder -I"$D11" -I"$D11/mft" $MFT_SRCS "$D11/mft/mft_h264_decoder.def" $MFT_LIBS -Wl,--no-insert-timestamp
  $PREFIX-clang -shared -o "$OUT/mft_hevc_encoder_$TAG.dll" $MFT_CFLAGS -DMFT_BUILD_MODE=hevc_encoder -I"$D11" -I"$D11/mft" $MFT_SRCS "$D11/mft/mft_h264_decoder.def" $MFT_LIBS -Wl,--no-insert-timestamp
fi
endstep

# ---------------------------------------------------------------- D3D12
step "vkd3d-proton (UMD static libs)"
VK=$SRC/vkd3d-proton; VKB=$VK/build.umd-$TAG
if [ "$ARCH" = arm64 ] || [ "$ARCH" = arm64ec ]; then
  VKD3D_ARCH_ARGS=("-Dc_args=['-march=armv8.2-a+fp16+dotprod+rcpc']" "-Dcpp_args=['-march=armv8.2-a+fp16+dotprod+rcpc']")
else
  VKD3D_ARCH_ARGS=()
fi
[ -f "$VKB/build.ninja" ] || meson setup "$VKB" "$VK" --cross-file "$CROSSFILE" \
  --buildtype release -Doptimization=3 -Db_ndebug=true \
  "${VKD3D_ARCH_ARGS[@]}" \
  -Denable_umd=true -Denable_tests=false -Denable_extras=false -Denable_trace=false
ninja -C "$VKB" -j "$JOBS" \
  libs/vkd3d/libvkd3d-proton.a libs/vkd3d-shader/libvkd3d-shader.a \
  libs/vkd3d-common/libvkd3d_common.a subprojects/dxil-spirv/libdxil-spirv.a \
  subprojects/dxil-spirv/libdxbc_spv_module.a \
  subprojects/dxil-spirv/subprojects/dxbc-spirv/libdxbc_spv.a
endstep
step "dx12um_virtio.dll"
D12=$SRC/virtio-d3d12
ddk_headers "$D12/include/winddk" >/dev/null
make -C "$D12" -j"$JOBS" PREFIX=$PREFIX BUILD_DIR=build-$TAG LTO="$LTO" VKD3D_SRC="$VK" VKD3D_BUILD="$VKB" D3D11_DIR="$D11"
cp "$D12/build-$TAG/dist/dx12um_virtio.dll" "$OUT/"
endstep

# ---------------------------------------------------------------- Mesa (Turnip Vulkan + Freedreno/Zink OpenGL 4.6 WGL)
step "vulkan_freedreno.dll + glum_virtio.dll (Mesa)"
M=$SRC/mesa; MB=$M/build-$TAG
WDDM_INC=$OUT/wddm-inc; mkdir -p "$WDDM_INC"
cp "$D11/include/virtio_wddm_uapi.h" "$D11"/include/winddk/*.h "$WDDM_INC/"
if [ "$ARCH" = arm64 ]; then
  MESA_ARGS="['-I$WDDM_INC','-march=armv8.2-a+fp16+dotprod+rcpc']"
elif [ "$ARCH" = arm64ec ]; then
  MESA_ARGS="['-I$WDDM_INC','-fms-extensions','-march=armv8.2-a+fp16+dotprod+rcpc']"
else
  MESA_ARGS="['-I$WDDM_INC']"
fi
[ -f "$MB/build.ninja" ] || meson setup "$MB" "$M" --cross-file "$CROSSFILE" --buildtype release \
  -Doptimization=3 -Db_ndebug=true \
  -Dvulkan-drivers=freedreno -Dfreedreno-kmds=virtio -Dgallium-drivers=freedreno,zink -Dplatforms=windows \
  -Dllvm=disabled -Dopengl=true -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dglx=disabled \
  -Dgallium-wgl-dll-name=glum_virtio \
  -Dzstd=disabled -Dexpat=disabled -Dvalgrind=disabled -Dbuild-tests=false -Dmicrosoft-clc=disabled \
  "-Dc_args=$MESA_ARGS" "-Dcpp_args=$MESA_ARGS" \
  -Ddefault_library=static "-Dc_link_args=['-static','-lwinpthread']" "-Dcpp_link_args=['-static','-lwinpthread']"
ninja -C "$MB" -j "$JOBS" src/freedreno/vulkan/libvulkan_freedreno.dll src/gallium/targets/wgl/glum_virtio.dll
cp "$MB/src/freedreno/vulkan/libvulkan_freedreno.dll" "$OUT/vulkan_freedreno.dll"
cp "$MB/src/gallium/targets/wgl/glum_virtio.dll" "$OUT/glum_virtio.dll"
$PREFIX-strip --strip-debug --strip-unneeded "$OUT/vulkan_freedreno.dll" "$OUT/glum_virtio.dll"
grep -qa "Turnip Adreno" "$OUT/vulkan_freedreno.dll" || { echo "ERROR: $OUT/vulkan_freedreno.dll missing Turnip driver code (over-stripped / gc-sections)!"; exit 1; }
grep -qa "vdrm-wddm" "$OUT/glum_virtio.dll" || { echo "ERROR: $OUT/glum_virtio.dll missing vdrm-wddm code!"; exit 1; }
endstep

# ---------------------------------------------------------------- Vulkan loader
step "droidvm_vulkan.dll (Khronos Vulkan-Loader)"
VH=$SRC/vulkan-headers-install
[ -d "$VH" ] || { cmake -S "$SRC/Vulkan-Headers" -B "$SRC/build-vh" -G Ninja -DCMAKE_INSTALL_PREFIX="$VH" >/dev/null; cmake --install "$SRC/build-vh" >/dev/null; }
case $ARCH in
  arm64|arm64ec) PROC=ARM64; VL_CFLAGS="-O3 -DNDEBUG -march=armv8.2-a+fp16+dotprod+rcpc" ;;
  x86)           PROC=x86;   VL_CFLAGS="-O3 -DNDEBUG" ;;
esac
LB=$SRC/build-vulkan-loader-$TAG
cmake -S "$SRC/Vulkan-Loader" -B "$LB" -G Ninja \
  -DCMAKE_SYSTEM_NAME=Windows -DCMAKE_SYSTEM_PROCESSOR=$PROC \
  -DCMAKE_C_COMPILER=$PREFIX-clang -DCMAKE_CXX_COMPILER=$PREFIX-clang++ \
  -DCMAKE_RC_COMPILER=$PREFIX-windres -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS_RELEASE="$VL_CFLAGS" -DCMAKE_CXX_FLAGS_RELEASE="$VL_CFLAGS" \
  -DBUILD_TESTS=OFF -DBUILD_WERROR=OFF -DUSE_MASM=OFF -DUSE_GAS=OFF \
  -DVULKAN_HEADERS_INSTALL_DIR="$VH"
cmake --build "$LB" -j "$JOBS"
cp "$LB/loader/vulkan-1.dll" "$OUT/droidvm_vulkan.dll"
endstep

# ---------------------------------------------------------------- naming & ARM64X empty obj
if [ "$ARCH" = arm64 ] || [ "$ARCH" = arm64ec ]; then
  printf '\n' | $PREFIX-clang -x c -c - -o "$OUT/empty_$TAG.obj"
fi
if [ "$ARCH" != arm64 ]; then
  # The UMD looks for <name>_x86.dll / <name>_arm64ec.dll next to the native ones.
  for f in dx11um_virtio dx12um_virtio vulkan_freedreno droidvm_vulkan glum_virtio; do
    mv "$OUT/$f.dll" "$OUT/${f}_$TAG.dll"
  done
fi
rm -rf "$OUT/wddm-inc"
# Every shipped DLL may only import Windows system DLLs: the driver store has no
# room for mingw runtimes (a missing libz-1.dll silently broke Turnip in build-5).
for f in "$OUT"/*.dll; do
  bad=$(llvm-objdump -p "$f" | sed -n 's/^ *DLL Name: //p' | grep -viE '^(api-ms-win-.*|ext-ms-win-.*|kernel32|kernelbase|user32|gdi32|advapi32|version|cfgmgr32|ole32|oleaut32|shell32|shlwapi|ws2_32|dxgi|d3d11|d3d12|dxcore|gdi32full|ntdll|bcrypt|setupapi|winmm|dbghelp|msvcrt|ucrtbase|mfplat|evr|avrt|opengl32)\.dll$' || true)
  [ -z "$bad" ] || { echo "ERROR: $f imports non-system DLLs: $bad"; exit 1; }
done
ls -la "$OUT"
