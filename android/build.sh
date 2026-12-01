#!/usr/bin/env bash
# 在 Linux x86_64（CI 为 Ubuntu 24.04）上用 Android NDK 交叉编译 Android 的 libmpv.so（LGPL）与 media_kit 需要的
# libmediakitandroidhelper.so，供 Tsumugi 的 Android 版使用。架构：arm64-v8a、armeabi-v7a、x86_64、x86；最低 API 24。
#
# 用法：android/build.sh <工作目录> <输出目录>
#   需要：meson、ninja、nasm、pkg-config、python3、curl、unzip、xz、zip。
#   NDK 由本脚本按 toolchain.tsv 下载并校验 sha256。
#
# 只用 sources.tsv 中按 sha256 校验过的发布包；第三方组件全部静态链接进 libmpv.so，只依赖 Android 系统库。
# 产物与 media_kit_libs_android_video 的原生库同名同布局（lib/<ABI>/libmpv.so、lib/<ABI>/libmediakitandroidhelper.so），
# libmpv.so 额外导出 media_kit 需要的 mpv_lavc_set_java_vm（patches/mpv-*-lavc-set-java-vm.patch）。
# 输出：
#   <TAG>.zip              lib/<ABI>/*.so、include/mpv/*.h、licenses/、BUILD_INFO.txt
#   <TAG>-sources.tar      对应源码：sources.tsv 中的全部发布包 + 本目录的构建脚本 + BUILD_INFO.txt
#   SHA256SUMS
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORK=$(mkdir -p "$1" && cd "$1" && pwd)
OUT=$(mkdir -p "$2" && cd "$2" && pwd)
TAG=$(tr -d '[:space:]' < "$HERE/VERSION")
API=24
ABIS=(arm64-v8a armeabi-v7a x86_64 x86)
DL=$WORK/dl
SRC=$WORK/src
JOBS=$(nproc)

rm -rf "$SRC" "$WORK/build" "$WORK/prefix"
mkdir -p "$DL" "$SRC"

# 从源码包重新构建时（本脚本位于 <TAG>-sources/build-scripts/），优先使用包内 tarballs/ 中的归档。
BUNDLED=$(cd "$HERE/.." && pwd)/tarballs

fetch() { # fetch <地址> <sha256> <保存路径>
  local url=$1 sha=$2 dest=$3 tmp
  if [[ -f "$dest" ]] && echo "$sha  $dest" | sha256sum -c --status -; then
    return
  fi
  rm -f "$dest"
  if [[ -f "$BUNDLED/$(basename "$dest")" ]]; then
    cp "$BUNDLED/$(basename "$dest")" "$dest.bundled"
    tmp=$dest.bundled
  else
    # 只用 https（含每次重定向）；限制连接 / 总时长与大小，校验通过后才放入缓存。
    tmp=$(mktemp "$dest.XXXXXX")
    curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' --connect-timeout 30 --max-time 1800 \
      --max-filesize 1073741824 -o "$tmp" "$url" || { rm -f "$tmp"; return 1; }
  fi
  if ! echo "$sha  $tmp" | sha256sum -c --status -; then
    echo "sha256 mismatch: $url" >&2
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$dest"
  echo "$sha  $dest" | sha256sum -c -
}

# ---- 0. NDK ----
IFS=$'\t' read -r TC_NAME TC_VERSION TC_URL TC_SHA TC_FILE < <(grep -v '^#' "$HERE/toolchain.tsv")
fetch "$TC_URL" "$TC_SHA" "$DL/$TC_FILE"
rm -rf "$WORK/toolchain"; mkdir -p "$WORK/toolchain"
unzip -q "$DL/$TC_FILE" -d "$WORK/toolchain"
NDK=$(echo "$WORK"/toolchain/android-ndk-*)
TC=$NDK/toolchains/llvm/prebuilt/linux-x86_64
[[ -x "$TC/bin/clang" ]] || { echo "NDK clang not found under $TC" >&2; exit 1; }
export PATH="$TC/bin:$PATH"

# ---- 1. 下载并校验 ----
declare -A FILE
while IFS=$'\t' read -r name version license url sha file; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  fetch "$url" "$sha" "$DL/$file"
  FILE[$name]=$DL/$file
done < "$HERE/sources.tsv"

extract() { # extract <组件> <目标目录>
  mkdir -p "$2"
  tar -xf "${FILE[$1]}" -C "$2" --strip-components=1
}
for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi dav1d media-kit-android-helper; do
  extract "$name" "$SRC/$name"
done
for sub in glad jinja markupsafe fast_float; do
  rm -rf "$SRC/libplacebo/3rdparty/$sub"
  extract "$sub" "$SRC/libplacebo/3rdparty/$sub"
done
# 本仓库的补丁（android/patches/<组件>-*.patch，-p1），说明写在各补丁文件开头。
for patch in "$HERE"/patches/*.patch; do
  [[ -e "$patch" ]] || continue
  component=$(basename "$patch"); component=${component%%-*}
  patch -d "$SRC/$component" -p1 --forward < "$patch"
done
# libplacebo 的 Vulkan 桩代码（即使不启用 Vulkan 后端）需要这份头文件子模块。
rm -rf "$SRC/libplacebo/3rdparty/Vulkan-Headers"
extract vulkan-headers "$SRC/libplacebo/3rdparty/Vulkan-Headers"

# ---- 2. FFmpeg 组件（LGPL-3.0+：--enable-version3，不加 --enable-gpl / --enable-nonfree；与 Windows 的构建一致） ----
# 只保留播放需要的部分：协议只有 http / tcp（Tsumugi 的所有播放请求经其本地媒体代理，FFmpeg 的协议白名单只有 http,tcp），
# 不带 TLS、不带 DASH（apiVersion 1 不支持）、不带 rtmp / rtsp / udp / file 等。另加 MediaCodec 硬解码器（mpv 的 mediacodec-copy）。
FF_DECODERS=(
  h264 hevc vp8 vp9 av1 libdav1d mpeg1video mpeg2video mpeg4 h263 h263p flv vp6 vp6a vp6f theora
  msmpeg4v1 msmpeg4v2 msmpeg4v3 wmv1 wmv2 wmv3 vc1 mjpeg png webp bmp
  h264_mediacodec hevc_mediacodec mpeg2_mediacodec mpeg4_mediacodec vp8_mediacodec vp9_mediacodec av1_mediacodec
  aac aac_latm ac3 eac3 mp1 mp1float mp2 mp2float mp3 mp3float opus vorbis flac alac dca truehd mlp wmav1 wmav2
  wmapro wavpack
  ass ssa srt subrip webvtt movtext text dvbsub dvdsub pgssub
)
FF_DEMUXERS=(
  hls mpegts mpegtsraw mov matroska flv live_flv avi asf mpegps mpegvideo h264 hevc m4v av1 aac ac3 eac3 mp3
  flac ogg wav w64 latm loas dts dtshd truehd wv webvtt srt ass image2 image_png_pipe image_jpeg_pipe image_webp_pipe
)
FF_PARSERS=(
  h264 hevc vp8 vp9 av1 mpeg4video mpegvideo h263 vc1 mjpeg png webp aac aac_latm ac3 mpegaudio flac opus vorbis
  dca mlp dvbsub dvdsub
)
FF_BSFS=(h264_mp4toannexb hevc_mp4toannexb aac_adtstoasc extract_extradata vp9_superframe_split av1_frame_split
  av1_frame_merge null)
FF_FILTERS=(buffer buffersink abuffer abuffersink format aformat null anull aresample scale)
join() { local IFS=,; echo "$*"; }

# libmpv.so / libmediakitandroidhelper.so 只允许依赖的 Android 系统库（NDK 稳定 API）。
SYSTEM_LIBS='^(libc|libm|libdl|liblog|libandroid|libEGL|libGLESv2|libGLESv3|libOpenSLES|libmediandk|libz)\.so$'
LINK_FLAGS=(-Wl,-z,max-page-size=16384 -Wl,--gc-sections -Wl,--exclude-libs,ALL -Wl,--no-undefined)

build_abi() { # build_abi <ABI>
  local abi=$1 cc_triple cpu_family cpu ff_arch ff_cpu ff_extra=() ass_asm=enabled
  case "$abi" in
    arm64-v8a)   cc_triple=aarch64-linux-android;    cpu_family=aarch64; cpu=armv8-a; ff_arch=aarch64; ff_cpu=armv8-a ;;
    # libass 的汇编只有 x86 与 aarch64 版本。
    armeabi-v7a) cc_triple=armv7a-linux-androideabi; cpu_family=arm;     cpu=armv7-a; ff_arch=arm;     ff_cpu=armv7-a
                 ass_asm=disabled ;;
    x86_64)      cc_triple=x86_64-linux-android;     cpu_family=x86_64;  cpu=x86_64;  ff_arch=x86_64;  ff_cpu=generic ;;
    # 32 位 x86：FFmpeg 与 libass 的汇编不是位置无关代码（会产生 Android 拒绝加载的文本重定位），关闭。
    x86)         cc_triple=i686-linux-android;       cpu_family=x86;     cpu=i686;    ff_arch=x86;     ff_cpu=i686
                 ff_extra=(--disable-asm); ass_asm=disabled ;;
    *) echo "unknown ABI $abi" >&2; return 1 ;;
  esac
  local CC=$TC/bin/$cc_triple$API-clang CXX=$TC/bin/$cc_triple$API-clang++
  # NDK sysroot 中该架构的库目录（32 位 ARM 为 arm-linux-androideabi）。
  local SYSLIB=$TC/sysroot/usr/lib/${cc_triple/armv7a/arm}
  local PREFIX=$WORK/prefix/$abi BUILD=$WORK/build/$abi
  mkdir -p "$PREFIX" "$BUILD"
  export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig" PKG_CONFIG_PATH= PKG_CONFIG_SYSROOT_DIR=

  local CROSS=$BUILD/cross.txt
  cat > "$CROSS" <<EOF
[binaries]
c = '$CC'
cpp = '$CXX'
ar = 'llvm-ar'
nm = 'llvm-nm'
strip = 'llvm-strip'
nasm = 'nasm'
pkg-config = 'pkg-config'

[built-in options]
c_args = ['-O2']
cpp_args = ['-O2']
c_link_args = ['-Wl,-z,max-page-size=16384']
cpp_link_args = ['-Wl,-z,max-page-size=16384']

[host_machine]
system = 'android'
cpu_family = '$cpu_family'
cpu = '$cpu'
endian = 'little'
EOF

  meson_static() { # meson_static <组件> [选项…]
    local name=$1; shift
    meson setup "$BUILD/$name" "$SRC/$name" --cross-file "$CROSS" --prefix "$PREFIX" --libdir lib \
      --buildtype release -Db_ndebug=true -Ddefault_library=static --wrap-mode=nodownload "$@"
    ninja -C "$BUILD/$name" -j "$JOBS"
    ninja -C "$BUILD/$name" install
  }

  # ---- 依赖（全部静态库；zlib 用系统 libz.so） ----
  meson_static freetype -Dbrotli=disabled -Dharfbuzz=disabled -Dpng=disabled -Dzlib=system -Dbzip2=disabled \
    -Dtests=disabled
  meson_static fribidi -Ddocs=false -Dbin=false -Dtests=false
  meson_static harfbuzz -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled \
    -Dicu=disabled -Dgraphite=disabled -Dfontations=disabled -Dgdi=disabled -Ddirectwrite=disabled \
    -Dcoretext=disabled -Dharfrust=disabled -Dkbts=disabled -Dwasm=disabled -Draster=disabled -Dvector=disabled \
    -Dgpu=disabled -Dgpu_demo=disabled -Dsubset=disabled -Dtests=disabled -Dintrospection=disabled -Ddocs=disabled \
    -Dutilities=disabled -Dbenchmark=disabled -Dpng=disabled -Dzlib=disabled
  meson_static libass -Dfontconfig=disabled -Ddirectwrite=disabled -Dcoretext=disabled -Dasm=$ass_asm \
    -Dlibunibreak=disabled -Drequire-system-font-provider=false -Dtest=disabled -Dcompare=disabled \
    -Dprofile=disabled -Dfuzz=disabled -Dcheckasm=disabled
  meson_static dav1d -Denable_tools=false -Denable_examples=false -Denable_tests=false -Denable_docs=false \
    -Dbitdepths="['8','16']"

  # ---- FFmpeg ----
  FF_CONFIGURE=(
    --prefix="$PREFIX" --enable-cross-compile --target-os=android --arch=$ff_arch --cpu=$ff_cpu
    --cc="$CC" --cxx="$CXX" --ar=llvm-ar --nm=llvm-nm --ranlib=llvm-ranlib --strip=llvm-strip
    --pkg-config=pkg-config --pkg-config-flags=--static --extra-ldflags=-Wl,-z,max-page-size=16384
    --enable-version3 --enable-static --disable-shared --disable-programs --disable-doc --disable-debug --disable-autodetect
    --disable-everything --disable-avdevice
    --enable-avcodec --enable-avformat --enable-avfilter --enable-swscale --enable-swresample --enable-network
    --enable-pthreads --enable-jni --enable-mediacodec --enable-zlib --enable-libdav1d --enable-runtime-cpudetect
    --enable-protocol=http,tcp
    --enable-decoder="$(join "${FF_DECODERS[@]}")" --enable-decoder='pcm_*'
    --enable-demuxer="$(join "${FF_DEMUXERS[@]}")"
    --enable-parser="$(join "${FF_PARSERS[@]}")"
    --enable-bsf="$(join "${FF_BSFS[@]}")"
    --enable-filter="$(join "${FF_FILTERS[@]}")"
    "${ff_extra[@]}"
  )
  [[ "$abi" == arm64-v8a ]] && FF_CONFIGURE_ARM64=("${FF_CONFIGURE[@]}")
  mkdir -p "$BUILD/ffmpeg"
  (cd "$BUILD/ffmpeg" && "$SRC/ffmpeg/configure" "${FF_CONFIGURE[@]}")
  # 许可证门禁：FFmpeg 必须是 LGPL v3+，且没有 GPL / nonfree 组件。
  grep -q '^#define FFMPEG_LICENSE "LGPL version 3 or later"$' "$BUILD/ffmpeg/config.h" ||
    { echo 'FFmpeg license is not LGPL v3+' >&2; return 1; }
  grep -q '^#define CONFIG_GPL 0$' "$BUILD/ffmpeg/config.h" && grep -q '^#define CONFIG_NONFREE 0$' "$BUILD/ffmpeg/config.h" ||
    { echo 'FFmpeg configured with GPL / nonfree' >&2; return 1; }
  make -C "$BUILD/ffmpeg" -j "$JOBS"
  make -C "$BUILD/ffmpeg" install

  # ---- libplacebo（mpv 0.37 起必需；只要 OpenGL (ES) 后端） ----
  meson_static libplacebo -Dvulkan=disabled -Dvk-proc-addr=disabled -Dopengl=enabled -Dgl-proc-addr=disabled \
    -Dd3d11=disabled -Dglslang=disabled -Dshaderc=disabled -Dlcms=disabled -Ddovi=enabled -Dlibdovi=disabled \
    -Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false -Dunwind=disabled -Dxxhash=disabled

  # libplacebo / HarfBuzz 含 C++ 代码，而 mpv 用 C 编译器链接：静态链接时需要显式带上 NDK 的静态 libc++。
  # 加在 Libs: 行（mpv 不以 prefer_static 构建时 meson 不读 Libs.private），用归档的完整路径（由 meson 放进同一个链接组，
  # 不会像重复的 -lc++_static 那样被去重到 libplacebo.a 之前，漏掉 libplacebo 用到的 std::to_chars）。
  [[ -f "$SYSLIB/libc++_static.a" && -f "$SYSLIB/libc++abi.a" ]] || { echo "libc++_static.a not found in $SYSLIB" >&2; return 1; }
  local cxxlibs="$SYSLIB/libc++_static.a $SYSLIB/libc++abi.a"
  for pc in libplacebo harfbuzz; do
    grep -q -- 'libc++_static' "$PREFIX/lib/pkgconfig/$pc.pc" ||
      sed -i "s#^Libs:.*#& $cxxlibs#" "$PREFIX/lib/pkgconfig/$pc.pc"
    grep -q -- 'libc++_static' "$PREFIX/lib/pkgconfig/$pc.pc" || { echo "cannot add libc++ to $pc.pc" >&2; return 1; }
  done

  # ---- mpv → libmpv.so ----
  # 不加 -Dprefer_static：本目录的依赖本来只有静态库，而系统库（libz 等）要按 .so 链接，不能取 NDK 自带的 libz.a。
  # --auto-features=disabled：只开下面显式列出的特性（不带 lua / javascript / libarchive / iconv / 网络库等）。
  # 画面：media_kit 在 Android 上用 vo=gpu、gpu-context=android（egl-android），硬解 mediacodec(-copy)（android-media-ndk）。
  # 声音：audiotrack（JNI）/ aaudio（运行时 dlopen，API 26+）/ opensles。
  meson setup "$BUILD/mpv" "$SRC/mpv" --cross-file "$CROSS" --prefix "$PREFIX" --libdir lib \
    --buildtype release -Db_ndebug=true -Ddefault_library=shared --wrap-mode=nodownload \
    --auto-features=disabled -Dgpl=false -Dcplayer=false -Dlibmpv=true -Dbuild-date=false -Dtests=false \
    -Dgl=enabled -Degl-android=enabled -Dandroid-media-ndk=enabled \
    -Daudiotrack=enabled -Daaudio=enabled -Dopensles=enabled -Dzlib=enabled -Dvector=enabled \
    -Dc_link_args="['-Wl,-z,max-page-size=16384', '-Wl,--gc-sections', '-Wl,--exclude-libs,ALL', '-Wl,--no-undefined']"
  ninja -C "$BUILD/mpv" -j "$JOBS"
  ninja -C "$BUILD/mpv" install
  python3 - "$BUILD/mpv/meson-info/intro-buildoptions.json" <<'PY'
import json, sys
opts = {o["name"]: o["value"] for o in json.load(open(sys.argv[1]))}
if opts.get("gpl") is not False:
    sys.exit("mpv gpl option is not false")
PY

  # ---- libmediakitandroidhelper.so（media_kit 的 Android 辅助库，与 media_kit 官方构建相同的单个源文件） ----
  "$CXX" -shared -fPIC -O2 -std=gnu++17 -fvisibility=hidden -static-libstdc++ \
    -o "$PREFIX/lib/libmediakitandroidhelper.so" "$SRC/media-kit-android-helper/app/src/main/cpp/native-lib.cpp" \
    -Wl,-soname,libmediakitandroidhelper.so "${LINK_FLAGS[@]}" -llog -landroid

  # ---- 检查 ----
  local lib
  for lib in libmpv.so libmediakitandroidhelper.so; do
    local f=$PREFIX/lib/$lib
    [[ -f "$f" ]] || { echo "$abi/$lib missing" >&2; return 1; }
    llvm-strip --strip-unneeded "$f"
    # SONAME 必须是不带版本号的文件名（APK 中只有这个文件）。
    llvm-readelf -d "$f" | grep -q "Library soname: \[$lib\]" || { echo "$abi/$lib: unexpected SONAME" >&2; return 1; }
    # 只依赖 Android 系统库。
    llvm-readelf -d "$f" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | sort -u > "$BUILD/$lib.needed"
    if grep -v -E "$SYSTEM_LIBS" "$BUILD/$lib.needed"; then
      echo "$abi/$lib depends on non-system libraries (listed above)" >&2; return 1
    fi
    # 没有文本重定位（Android 6+ 拒绝加载）。
    if llvm-readelf -d "$f" | grep -q TEXTREL; then echo "$abi/$lib has text relocations" >&2; return 1; fi
    # 16 KB 页对齐（Android 15+ 的 16 KB 页设备）。
    if llvm-readelf -lW "$f" | awk '$1 == "LOAD" { print $NF }' | grep -v -x '0x4000'; then
      echo "$abi/$lib: LOAD segments not 16 KB aligned" >&2; return 1
    fi
  done
  # zlib 用系统的 libz.so（不静态链接 NDK 的 libz.a，以免随包分发未列出的组件）。
  grep -q -x libz.so "$BUILD/libmpv.so.needed" || { echo "$abi/libmpv.so does not link the system libz.so" >&2; return 1; }
  # media_kit 经 FFI 查找的符号。
  llvm-nm -D --defined-only "$PREFIX/lib/libmpv.so" | awk '{ print $NF }' | sort -u > "$BUILD/libmpv.exports"
  for sym in mpv_create mpv_client_api_version mpv_lavc_set_java_vm; do
    grep -q -x "$sym" "$BUILD/libmpv.exports" || { echo "$abi/libmpv.so does not export $sym" >&2; return 1; }
  done
  if grep -v -E '^mpv_' "$BUILD/libmpv.exports"; then
    echo "$abi/libmpv.so exports non-mpv symbols (listed above)" >&2; return 1
  fi
  llvm-nm -D --defined-only "$PREFIX/lib/libmediakitandroidhelper.so" | awk '{ print $NF }' | sort -u \
    > "$BUILD/helper.exports"
  for sym in MediaKitAndroidHelperGetJavaVM MediaKitAndroidHelperGetFilesDir MediaKitAndroidHelperIsEmulator \
      MediaKitAndroidHelperGetAPILevel MediaKitAndroidHelperCopyAssetToFilesDir MediaKitAndroidHelperOpenFileDescriptor \
      MediaKitAndroidHelperCloseFileDescriptor \
      Java_com_alexmercerind_mediakitandroidhelper_MediaKitAndroidHelper_setApplicationContextNative; do
    grep -q -x "$sym" "$BUILD/helper.exports" || { echo "$abi/libmediakitandroidhelper.so does not export $sym" >&2; return 1; }
  done
}

for abi in "${ABIS[@]}"; do
  build_abi "$abi"
done

# ---- 打包 ----
PKG=$WORK/pkg/$TAG
rm -rf "$WORK/pkg"; mkdir -p "$PKG/include/mpv"
for abi in "${ABIS[@]}"; do
  mkdir -p "$PKG/lib/$abi"
  cp "$WORK/prefix/$abi/lib/libmpv.so" "$WORK/prefix/$abi/lib/libmediakitandroidhelper.so" "$PKG/lib/$abi/"
done
cp "$WORK/prefix/arm64-v8a/include/mpv/"*.h "$PKG/include/mpv/"

# 许可证与版权声明：随 .so 分发的每个组件（含静态链接的 NDK LLVM 运行库）。
LIC=$PKG/licenses
copy_license() { # copy_license <名称> <文件…>：至少要找到一个文件
  local name=$1 found=0 f; shift
  mkdir -p "$LIC/$name"
  for f in "$@"; do
    if [[ -f "$f" ]]; then cp "$f" "$LIC/$name/"; found=1; fi
  done
  [[ $found = 1 ]] || { echo "license files for $name not found: $*" >&2; exit 1; }
}
copy_license mpv "$SRC/mpv/LICENSE.LGPL" "$SRC/mpv/Copyright"
copy_license ffmpeg "$SRC/ffmpeg/LICENSE.md" "$SRC/ffmpeg/COPYING.LGPLv3" "$SRC/ffmpeg/COPYING.LGPLv2.1" "$SRC/ffmpeg/COPYING.GPLv3"
copy_license libplacebo "$SRC/libplacebo/LICENSE"
copy_license glad "$SRC/libplacebo/3rdparty/glad/LICENSE"
copy_license fast_float "$SRC/libplacebo/3rdparty/fast_float/LICENSE-MIT"
copy_license libass "$SRC/libass/COPYING"
copy_license freetype "$SRC/freetype/LICENSE.TXT" "$SRC/freetype/docs/FTL.TXT"
copy_license harfbuzz "$SRC/harfbuzz/COPYING"
copy_license fribidi "$SRC/fribidi/COPYING"
copy_license dav1d "$SRC/dav1d/COPYING"
copy_license media-kit-android-helper "$SRC/media-kit-android-helper/LICENSE"
# 静态链接的 NDK LLVM 运行库（libc++ / libc++abi / libunwind / compiler-rt builtins）：文本在 licenses/。
copy_license toolchain-runtime "$HERE/licenses/llvm-runtime.txt"

{
  echo "# $TAG"
  echo "# 由 Tsumugi-libmpv 仓库的 android/build.sh 构建。架构：${ABIS[*]}；最低 API $API。"
  echo
  echo "## 源码（sources.tsv）"
  grep -v '^#' "$HERE/sources.tsv"
  echo
  echo "## 工具链"
  echo "$TC_NAME $TC_VERSION ($TC_FILE, sha256 $TC_SHA)"
  "$TC/bin/clang" --version | head -1
  echo "meson $(meson --version)"
  echo "ninja $(ninja --version)"
  nasm -v
  echo
  echo "## FFmpeg configure（arm64-v8a；其他架构只有 --arch / --cpu / --cc / --cxx 不同，x86 另加 --disable-asm）"
  printf '%q ' "${FF_CONFIGURE_ARM64[@]}" | sed "s#$WORK/prefix/[a-z0-9_-]*#<prefix>#g; s#$TC/bin/#<ndk>/#g"
  echo
  echo
  for abi in "${ABIS[@]}"; do
    echo "## $abi：mpv 实际启用的特性（config.h 中为 1 的 HAVE_*）"
    sed -n 's/^#define HAVE_\([A-Z0-9_]*\) 1$/\1/p' "$WORK/build/$abi/mpv/config.h" | tr 'A-Z_' 'a-z-' | sort | tr '\n' ' '
    echo
    echo "## $abi：依赖的系统库"
    for lib in libmpv.so libmediakitandroidhelper.so; do
      echo "$lib: $(tr '\n' ' ' < "$WORK/build/$abi/$lib.needed")"
    done
    echo
  done
  echo "## mpv meson 选项（gpl / libmpv / cplayer 与显式开启的特性；其余为 auto，被 --auto-features=disabled 关闭）"
  python3 - "$WORK/build/arm64-v8a/mpv/meson-info/intro-buildoptions.json" <<'PY'
import json, sys
for o in json.load(open(sys.argv[1])):
    if o["section"] == "user" and o["value"] not in ("auto",):
        print(f'{o["name"]}={o["value"]}')
PY
} > "$PKG/BUILD_INFO.txt"

rm -f "$OUT/$TAG.zip" "$OUT/$TAG-sources.tar"
(cd "$WORK/pkg" && zip -qr -X "$OUT/$TAG.zip" "$TAG")

SRCPKG=$WORK/srcpkg/$TAG-sources
rm -rf "$WORK/srcpkg"; mkdir -p "$SRCPKG/tarballs" "$SRCPKG/build-scripts"
while IFS=$'\t' read -r name version license url sha file; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  cp "$DL/$file" "$SRCPKG/tarballs/"
done < "$HERE/sources.tsv"
cp -r "$HERE"/. "$SRCPKG/build-scripts/"
[[ -f "$HERE/../LICENSE" ]] && cp "$HERE/../LICENSE" "$SRCPKG/LICENSE"
cp -r "$PKG/licenses" "$SRCPKG/licenses"
cp "$PKG/BUILD_INFO.txt" "$SRCPKG/"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2000-01-01 00:00Z' \
  -cf "$OUT/$TAG-sources.tar" -C "$WORK/srcpkg" "$TAG-sources"

(cd "$OUT" && sha256sum "$TAG.zip" "$TAG-sources.tar" > SHA256SUMS && cat SHA256SUMS)
ls -l "$PKG"/lib/*/ "$OUT"
