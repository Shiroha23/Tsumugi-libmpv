#!/usr/bin/env bash
# 在 macOS（CI 为 GitHub Actions 的 macOS runner，Xcode 见 BUILD_INFO.txt）上构建 iOS 的 libmpv（LGPL），
# 供 Tsumugi 的 iOS 版使用：Mpv.xcframework，含设备（ios-arm64）与模拟器（ios-arm64_x86_64-simulator）两个切片；
# 最低 iOS 15.0（与 Tsumugi 的 IPHONEOS_DEPLOYMENT_TARGET 相同）。
#
# 用法：ios/build.sh <工作目录> <输出目录>
#   需要：Xcode（含 iOS 与模拟器 SDK）、meson、ninja、nasm、pkg-config、python3、curl、xz、zip。
#
# 只用 sources.tsv 中按 sha256 校验过的发布包；第三方组件全部静态链接进 Mpv.framework/Mpv（动态库），
# 只依赖 iOS 系统库与系统框架。产物与 media_kit_libs_ios_video 原来的 Mpv.xcframework 同名同布局
# （media_kit 经 FFI 打开 Mpv.framework/Mpv，media_kit_video 以 -framework Mpv 链接）。
# 输出：
#   <TAG>.zip              Mpv.xcframework/、include/mpv/*.h、licenses/、BUILD_INFO.txt
#   <TAG>-sources.tar      对应源码：sources.tsv 中的全部发布包 + 本目录的构建脚本 + BUILD_INFO.txt
#   SHA256SUMS
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORK=$(mkdir -p "$1" && cd "$1" && pwd)
OUT=$(mkdir -p "$2" && cd "$2" && pwd)
TAG=$(tr -d '[:space:]' < "$HERE/VERSION")
MPV_VERSION=$(awk -F'\t' '$1 == "mpv" { print $2 }' "$HERE/sources.tsv")
MIN_IOS=15.0
# 切片：名称 SDK 目标三元组
SLICES=(
  "iphoneos-arm64 iphoneos arm64-apple-ios$MIN_IOS"
  "iphonesimulator-arm64 iphonesimulator arm64-apple-ios$MIN_IOS-simulator"
  "iphonesimulator-x86_64 iphonesimulator x86_64-apple-ios$MIN_IOS-simulator"
)
DL=$WORK/dl
SRC=$WORK/src
JOBS=$(sysctl -n hw.ncpu)

[[ "$(uname -s)" == Darwin ]] || { echo "ios/build.sh must run on macOS" >&2; exit 1; }
rm -rf "$SRC" "$WORK/build" "$WORK/prefix" "$WORK/frameworks"
mkdir -p "$DL" "$SRC"

# 从源码包重新构建时（本脚本位于 <TAG>-sources/build-scripts/），优先使用包内 tarballs/ 中的归档。
BUNDLED=$(cd "$HERE/.." && pwd)/tarballs

sha256_ok() { # sha256_ok <sha256> <文件>
  [[ "$(shasum -a 256 "$2" | cut -d' ' -f1)" == "$1" ]]
}

fetch() { # fetch <地址> <sha256> <保存路径>
  local url=$1 sha=$2 dest=$3 tmp
  if [[ -f "$dest" ]] && sha256_ok "$sha" "$dest"; then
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
  if ! sha256_ok "$sha" "$tmp"; then
    echo "sha256 mismatch: $url" >&2
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$dest"
  echo "$sha  $dest: OK"
}

# ---- 1. 下载并校验 ----
# bash 3.2（macOS 自带）没有关联数组：保存文件名按组件名存到 FILE_<组件> 变量。
file_var() { echo "FILE_${1//[-.]/_}"; }
while IFS=$'\t' read -r name version license url sha file; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  fetch "$url" "$sha" "$DL/$file"
  printf -v "$(file_var "$name")" '%s' "$DL/$file"
done < "$HERE/sources.tsv"

extract() { # extract <组件> <目标目录>
  local var; var=$(file_var "$1")
  mkdir -p "$2"
  tar -xf "${!var}" -C "$2" --strip-components=1
}
for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi dav1d; do
  extract "$name" "$SRC/$name"
done
for sub in glad jinja markupsafe fast_float; do
  rm -rf "$SRC/libplacebo/3rdparty/$sub"
  extract "$sub" "$SRC/libplacebo/3rdparty/$sub"
done
# 本仓库的补丁（ios/patches/<组件>-*.patch，-p1），说明写在各补丁文件开头。
for patch in "$HERE"/patches/*.patch; do
  [[ -e "$patch" ]] || continue
  component=$(basename "$patch"); component=${component%%-*}
  patch -d "$SRC/$component" -p1 --forward < "$patch"
done
# libplacebo 的 Vulkan 桩代码（即使不启用 Vulkan 后端）需要这份头文件子模块。
rm -rf "$SRC/libplacebo/3rdparty/Vulkan-Headers"
extract vulkan-headers "$SRC/libplacebo/3rdparty/Vulkan-Headers"

# ---- 2. FFmpeg 组件（LGPL-3.0+：--enable-version3，不加 --enable-gpl / --enable-nonfree；与 Windows / Android 一致） ----
# 只保留播放需要的部分：协议只有 http / tcp（Tsumugi 的所有播放请求经其本地媒体代理，FFmpeg 的协议白名单只有 http,tcp），
# 不带 TLS、不带 DASH（apiVersion 1 不支持）、不带 rtmp / rtsp / udp / file 等。另加 VideoToolbox 硬解（mpv 的 videotoolbox）。
FF_DECODERS=(
  h264 hevc vp8 vp9 av1 libdav1d mpeg1video mpeg2video mpeg4 h263 h263p flv vp6 vp6a vp6f theora
  msmpeg4v1 msmpeg4v2 msmpeg4v3 wmv1 wmv2 wmv3 vc1 mjpeg png webp bmp
  aac aac_latm ac3 eac3 mp1 mp1float mp2 mp2float mp3 mp3float opus vorbis flac alac dca truehd mlp wmav1 wmav2
  wmapro wavpack
  ass ssa srt subrip webvtt movtext text dvbsub dvdsub pgssub
)
FF_HWACCELS=(h264_videotoolbox hevc_videotoolbox vp9_videotoolbox av1_videotoolbox mpeg1_videotoolbox
  mpeg2_videotoolbox mpeg4_videotoolbox h263_videotoolbox)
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

CLANG=$(xcrun -f clang)
CLANGXX=$(xcrun -f clang++)
AR=$(xcrun -f ar)
RANLIB=$(xcrun -f ranlib)
NM=$(xcrun -f nm)
STRIP=$(xcrun -f strip)

build_slice() { # build_slice <切片名> <SDK> <目标三元组>
  local slice=$1 sdk=$2 triple=$3 cpu_family cpu ff_arch ff_cpu ass_asm=enabled
  case "$triple" in
    arm64-*)  cpu_family=aarch64; cpu=arm64;  ff_arch=aarch64; ff_cpu=armv8-a ;;
    x86_64-*) cpu_family=x86_64;  cpu=x86_64; ff_arch=x86_64;  ff_cpu=generic ;;
    *) echo "unknown target $triple" >&2; return 1 ;;
  esac
  local SDKROOT_PATH; SDKROOT_PATH=$(xcrun --sdk "$sdk" --show-sdk-path)
  local PREFIX=$WORK/prefix/$slice BUILD=$WORK/build/$slice
  mkdir -p "$PREFIX" "$BUILD"
  export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig" PKG_CONFIG_PATH= PKG_CONFIG_SYSROOT_DIR=
  # mpv 的 TOOLS/macos-sdk-version.py 默认取 macOS SDK，并把它的 -isysroot 加到链接参数；这里指向本切片的 SDK。
  export MACOS_SDK=$SDKROOT_PATH MACOS_SDK_VERSION
  MACOS_SDK_VERSION=$(xcrun --sdk "$sdk" --show-sdk-version)
  local FLAGS="'-target', '$triple', '-isysroot', '$SDKROOT_PATH'"

  local CROSS=$BUILD/cross.txt
  cat > "$CROSS" <<EOF
[binaries]
c = '$CLANG'
cpp = '$CLANGXX'
objc = '$CLANG'
objcpp = '$CLANGXX'
ar = '$AR'
nm = '$NM'
strip = '$STRIP'
nasm = 'nasm'
pkg-config = 'pkg-config'

[built-in options]
c_args = [$FLAGS, '-O2']
cpp_args = [$FLAGS, '-O2']
objc_args = [$FLAGS, '-O2']
objcpp_args = [$FLAGS, '-O2']
c_link_args = [$FLAGS]
cpp_link_args = [$FLAGS]
objc_link_args = [$FLAGS]
objcpp_link_args = [$FLAGS]

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'darwin'
subsystem = '$( [[ $sdk == iphoneos ]] && echo ios || echo ios-simulator )'
kernel = 'xnu'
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

  # ---- 依赖（全部静态库；zlib 用 iOS SDK 的系统库） ----
  meson_static freetype -Dbrotli=disabled -Dharfbuzz=disabled -Dpng=disabled -Dzlib=system -Dbzip2=disabled \
    -Dtests=disabled
  meson_static fribidi -Ddocs=false -Dbin=false -Dtests=false
  meson_static harfbuzz -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled \
    -Dicu=disabled -Dgraphite=disabled -Dfontations=disabled -Dgdi=disabled -Ddirectwrite=disabled \
    -Dcoretext=disabled -Dharfrust=disabled -Dkbts=disabled -Dwasm=disabled -Draster=disabled -Dvector=disabled \
    -Dgpu=disabled -Dgpu_demo=disabled -Dsubset=disabled -Dtests=disabled -Dintrospection=disabled -Ddocs=disabled \
    -Dutilities=disabled -Dbenchmark=disabled -Dpng=disabled -Dzlib=disabled
  # 字体：CoreText 字体提供者（系统字体，含中日韩字体；media_kit 原来的 iOS 构建也是这样）。
  meson_static libass -Dfontconfig=disabled -Ddirectwrite=disabled -Dcoretext=enabled -Dasm=$ass_asm \
    -Dlibunibreak=disabled -Drequire-system-font-provider=false -Dtest=disabled -Dcompare=disabled \
    -Dprofile=disabled -Dfuzz=disabled -Dcheckasm=disabled
  meson_static dav1d -Denable_tools=false -Denable_examples=false -Denable_tests=false -Denable_docs=false \
    -Dbitdepths="['8','16']"

  # ---- FFmpeg ----
  FF_CONFIGURE=(
    --prefix="$PREFIX" --enable-cross-compile --target-os=darwin --arch=$ff_arch --cpu=$ff_cpu
    --cc="$CLANG" --cxx="$CLANGXX" --ar="$AR" --nm="$NM" --ranlib="$RANLIB" --strip="$STRIP"
    --extra-cflags="-target $triple -isysroot $SDKROOT_PATH" --extra-objcflags="-target $triple -isysroot $SDKROOT_PATH"
    --extra-cxxflags="-target $triple -isysroot $SDKROOT_PATH" --extra-ldflags="-target $triple -isysroot $SDKROOT_PATH"
    --pkg-config=pkg-config --pkg-config-flags=--static
    --enable-version3 --enable-static --disable-shared --disable-programs --disable-doc --disable-debug --disable-autodetect
    --disable-everything --disable-avdevice --enable-pic
    --enable-avcodec --enable-avformat --enable-avfilter --enable-swscale --enable-swresample --enable-network
    --enable-pthreads --enable-videotoolbox --enable-zlib --enable-libdav1d --enable-runtime-cpudetect
    --enable-protocol=http,tcp
    --enable-decoder="$(join "${FF_DECODERS[@]}")" --enable-decoder='pcm_*'
    --enable-hwaccel="$(join "${FF_HWACCELS[@]}")"
    --enable-demuxer="$(join "${FF_DEMUXERS[@]}")"
    --enable-parser="$(join "${FF_PARSERS[@]}")"
    --enable-bsf="$(join "${FF_BSFS[@]}")"
    --enable-filter="$(join "${FF_FILTERS[@]}")"
  )
  [[ "$slice" == iphoneos-arm64 ]] && FF_CONFIGURE_DEVICE=("${FF_CONFIGURE[@]}")
  mkdir -p "$BUILD/ffmpeg"
  (cd "$BUILD/ffmpeg" && "$SRC/ffmpeg/configure" "${FF_CONFIGURE[@]}") ||
    { tail -80 "$BUILD/ffmpeg/ffbuild/config.log" >&2; return 1; }
  # 许可证门禁：FFmpeg 必须是 LGPL v3+，且没有 GPL / nonfree 组件。
  grep -q '^#define FFMPEG_LICENSE "LGPL version 3 or later"$' "$BUILD/ffmpeg/config.h" ||
    { echo 'FFmpeg license is not LGPL v3+' >&2; return 1; }
  grep -q '^#define CONFIG_GPL 0$' "$BUILD/ffmpeg/config.h" && grep -q '^#define CONFIG_NONFREE 0$' "$BUILD/ffmpeg/config.h" ||
    { echo 'FFmpeg configured with GPL / nonfree' >&2; return 1; }
  grep -q '^#define CONFIG_VIDEOTOOLBOX 1$' "$BUILD/ffmpeg/config.h" ||
    { echo 'FFmpeg configured without VideoToolbox' >&2; return 1; }
  make -C "$BUILD/ffmpeg" -j "$JOBS"
  make -C "$BUILD/ffmpeg" install

  # ---- libplacebo（mpv 0.37 起必需；只要 OpenGL (ES) 后端） ----
  meson_static libplacebo -Dvulkan=disabled -Dvk-proc-addr=disabled -Dopengl=enabled -Dgl-proc-addr=disabled \
    -Dd3d11=disabled -Dglslang=disabled -Dshaderc=disabled -Dlcms=disabled -Ddovi=enabled -Dlibdovi=disabled \
    -Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false -Dunwind=disabled -Dxxhash=disabled

  # libplacebo / HarfBuzz 含 C++ 代码，而 mpv 用 C 编译器链接：带上系统的 libc++（iOS 的 /usr/lib/libc++.1.dylib）。
  for pc in libplacebo harfbuzz; do
    grep -q -- '-lc++' "$PREFIX/lib/pkgconfig/$pc.pc" || sed -i '' 's#^Libs:.*#& -lc++#' "$PREFIX/lib/pkgconfig/$pc.pc"
    grep -q -- '-lc++' "$PREFIX/lib/pkgconfig/$pc.pc" || { echo "cannot add libc++ to $pc.pc" >&2; return 1; }
  done

  # ---- mpv → libmpv.dylib ----
  # -Dprefer_static：依赖按静态库链接并读取 pkg-config 的 Libs.private（iOS SDK 中的系统库只有 .tbd，不会误取静态版本）。
  # --auto-features=disabled：只开下面显式列出的特性（不带 lua / javascript / libarchive / iconv / 网络库等）。
  # 画面：media_kit_video 在设备上用 OpenGL ES 的渲染 API（gl + ios-gl 互操作，硬解 videotoolbox；
  # videotoolbox-gl 是 macOS 的 CGL 互操作，不开），
  # 在模拟器上用软件渲染 API（sw，总是可用）。声音：audiounit。
  # 导出符号只留 mpv_*（静态链接的 FFmpeg 等不导出，避免与应用中的其他库冲突）。
  # mpv 的 meson 没有为 ios-gl（EAGLContext）与 audiounit（AVAudioSession）声明 OpenGLES / AVFoundation 框架：
  # 这里显式链接，并以 -undefined error 链接，所有符号都绑定到确定的系统库（不留到运行时按名查找）。
  local EXPORTS=$BUILD/mpv-exports.txt
  echo '_mpv_*' > "$EXPORTS"
  local MPV_LINK="$FLAGS, '-Wl,-exported_symbols_list,$EXPORTS', '-Wl,-headerpad_max_install_names', '-Wl,-dead_strip'"
  MPV_LINK+=", '-Wl,-framework,OpenGLES', '-Wl,-framework,AVFoundation', '-Wl,-undefined,error'"
  meson setup "$BUILD/mpv" "$SRC/mpv" --cross-file "$CROSS" --prefix "$PREFIX" --libdir lib \
    --buildtype release -Db_ndebug=true -Ddefault_library=shared -Dprefer_static=true --wrap-mode=nodownload \
    --auto-features=disabled -Dgpl=false -Dcplayer=false -Dlibmpv=true -Dbuild-date=false -Dtests=false \
    -Dgl=enabled -Dplain-gl=enabled -Dios-gl=enabled -Daudiounit=enabled -Dzlib=enabled \
    -Dvector=enabled \
    -Dc_link_args="[$MPV_LINK]" -Dobjc_link_args="[$MPV_LINK]"
  # 诊断：libmpv 的链接命令中出现的 -undefined 选项（便于定位 dynamic_lookup 的来源）。
  grep -o -- '-undefined[, ][a-z_]*' "$BUILD/mpv/build.ninja" | sort | uniq -c || true
  ninja -C "$BUILD/mpv" -j "$JOBS"
  ninja -C "$BUILD/mpv" install
  python3 - "$BUILD/mpv/meson-info/intro-buildoptions.json" <<'PY'
import json, sys
opts = {o["name"]: o["value"] for o in json.load(open(sys.argv[1]))}
if opts.get("gpl") is not False:
    sys.exit("mpv gpl option is not false")
PY

  # ---- Mpv.framework ----
  local dylib; dylib=$(cd "$PREFIX/lib" && ls libmpv.*.dylib | grep -E '^libmpv\.[0-9]+\.dylib$' | head -1)
  [[ -n "$dylib" ]] || { echo "$slice: libmpv dylib missing" >&2; return 1; }
  local FW=$WORK/frameworks/$slice/Mpv.framework
  rm -rf "$FW"; mkdir -p "$FW"
  cp "$PREFIX/lib/$dylib" "$FW/Mpv"
  install_name_tool -id @rpath/Mpv.framework/Mpv "$FW/Mpv"
  "$STRIP" -x "$FW/Mpv"
  # 链接器给 arm64 加的临时签名在改动后失效：重新做临时签名（Xcode 嵌入时按应用的签名设置再签）。
  codesign --force --sign - "$FW/Mpv"
  local platform; [[ $sdk == iphoneos ]] && platform=iPhoneOS || platform=iPhoneSimulator
  cat > "$FW/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>Mpv</string>
	<key>CFBundleIdentifier</key>
	<string>io.github.shiroha23.tsumugi-libmpv.Mpv</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Mpv</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>$MPV_VERSION</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>$platform</string>
	</array>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>$MIN_IOS</string>
</dict>
</plist>
EOF
  plutil -lint "$FW/Info.plist"

  # ---- 检查 ----
  local f=$FW/Mpv
  # 平台与最低版本（模拟器切片必须标为 IOSSIMULATOR）。
  local want_platform; [[ $sdk == iphoneos ]] && want_platform=IOS || want_platform=IOSSIMULATOR
  xcrun vtool -show-build "$f" > "$BUILD/vtool.txt"
  grep -q "platform $want_platform\$" "$BUILD/vtool.txt" || { cat "$BUILD/vtool.txt" >&2; echo "$slice: wrong platform" >&2; return 1; }
  grep -q "minos $MIN_IOS\$" "$BUILD/vtool.txt" || { cat "$BUILD/vtool.txt" >&2; echo "$slice: wrong minos" >&2; return 1; }
  # 安装名与依赖：只允许 iOS 系统库（/usr/lib）与系统框架（/System/Library/Frameworks）。
  otool -D "$f" | tail -n +2 | grep -q -x '@rpath/Mpv.framework/Mpv' || { echo "$slice: unexpected install name" >&2; return 1; }
  otool -L "$f" | tail -n +3 | awk '{ print $1 }' | sort -u > "$BUILD/mpv.needed"
  if grep -v -E '^(/usr/lib/[^/]+\.dylib|/System/Library/Frameworks/[A-Za-z0-9]+\.framework/[A-Za-z0-9]+)$' "$BUILD/mpv.needed"; then
    echo "$slice: Mpv depends on non-system libraries (listed above)" >&2; return 1
  fi
  grep -q -x '/usr/lib/libz.1.dylib' "$BUILD/mpv.needed" || { echo "$slice: Mpv does not link the system libz" >&2; return 1; }
  # 每个外部符号都绑定到上面的某个库（两级命名空间），没有运行时按名查找（dynamic_lookup）的符号。
  if "$NM" -m -u "$f" | grep -E 'dynamically looked up|flat namespace'; then
    echo "$slice: Mpv has unbound symbols (listed above)" >&2; return 1
  fi
  # media_kit 经 FFI 查找的符号；除 mpv_* 外不导出其他符号。
  "$NM" -gU "$f" | awk '{ print $NF }' | sort -u > "$BUILD/mpv.exports"
  for sym in _mpv_create _mpv_client_api_version _mpv_render_context_create _mpv_render_context_render; do
    grep -q -x "$sym" "$BUILD/mpv.exports" || { echo "$slice: Mpv does not export $sym" >&2; return 1; }
  done
  if grep -v -E '^_mpv_' "$BUILD/mpv.exports"; then
    echo "$slice: Mpv exports non-mpv symbols (listed above)" >&2; return 1
  fi
  # mpv 实际启用了 OpenGL ES 渲染与 VideoToolbox 互操作（ios-gl）、AudioUnit。
  for feat in GL IOS_GL AUDIOUNIT; do
    grep -q "^#define HAVE_$feat 1\$" "$BUILD/mpv/config.h" || { echo "$slice: mpv built without $feat" >&2; return 1; }
  done
}

for entry in "${SLICES[@]}"; do
  # shellcheck disable=SC2086
  build_slice $entry
done

# ---- Mpv.xcframework：设备切片 + 模拟器通用二进制（arm64 + x86_64） ----
FWS=$WORK/frameworks
rm -rf "$FWS/iphonesimulator"; mkdir -p "$FWS/iphonesimulator"
cp -R "$FWS/iphonesimulator-arm64/Mpv.framework" "$FWS/iphonesimulator/"
# 在框架目录外合并并签名（与设备切片一样只签二进制，不生成 _CodeSignature/）。
lipo -create "$FWS/iphonesimulator-arm64/Mpv.framework/Mpv" "$FWS/iphonesimulator-x86_64/Mpv.framework/Mpv" \
  -output "$FWS/Mpv-simulator"
codesign --force --sign - "$FWS/Mpv-simulator"
mv "$FWS/Mpv-simulator" "$FWS/iphonesimulator/Mpv.framework/Mpv"
[[ ! -e "$FWS/iphonesimulator/Mpv.framework/_CodeSignature" ]] || { echo 'unexpected _CodeSignature' >&2; exit 1; }
PKG=$WORK/pkg/$TAG
rm -rf "$WORK/pkg"; mkdir -p "$PKG/include/mpv"
xcodebuild -create-xcframework \
  -framework "$FWS/iphoneos-arm64/Mpv.framework" \
  -framework "$FWS/iphonesimulator/Mpv.framework" \
  -output "$PKG/Mpv.xcframework"
# media_kit_video 的 podspec 按 .symlinks/mpv/ios 与 .symlinks/mpv/ios-simulator 查找框架，
# 由 media_kit_libs_ios_video 从切片目录名生成：两个切片目录必须是下面的名字。
for d in ios-arm64 ios-arm64_x86_64-simulator; do
  [[ -f "$PKG/Mpv.xcframework/$d/Mpv.framework/Mpv" ]] || { echo "Mpv.xcframework/$d missing" >&2; exit 1; }
done
[[ "$(lipo -archs "$PKG/Mpv.xcframework/ios-arm64/Mpv.framework/Mpv")" == arm64 ]] || { echo 'device slice is not arm64 only' >&2; exit 1; }
for a in arm64 x86_64; do
  lipo "$PKG/Mpv.xcframework/ios-arm64_x86_64-simulator/Mpv.framework/Mpv" -verify_arch "$a" ||
    { echo "simulator slice lacks $a" >&2; exit 1; }
done
cp "$WORK/prefix/iphoneos-arm64/include/mpv/"*.h "$PKG/include/mpv/"

# 许可证与版权声明：随框架分发的每个组件（含 clang 静态链接的 compiler-rt 内建函数库）。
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
# clang 自动静态链接的 compiler-rt 内建函数库（libclang_rt.ios(sim).a）：文本在 licenses/。
copy_license toolchain-runtime "$HERE/licenses/llvm-runtime.txt"

{
  echo "# $TAG"
  echo "# 由 Tsumugi-libmpv 仓库的 ios/build.sh 构建。Mpv.xcframework：ios-arm64（设备）、ios-arm64_x86_64-simulator；最低 iOS ${MIN_IOS}。"
  echo
  echo "## 源码（sources.tsv）"
  grep -v '^#' "$HERE/sources.tsv"
  echo
  echo "## 工具链"
  xcodebuild -version | tr '\n' ' '; echo
  echo "iphoneos SDK $(xcrun --sdk iphoneos --show-sdk-version), iphonesimulator SDK $(xcrun --sdk iphonesimulator --show-sdk-version)"
  "$CLANG" --version | head -1
  echo "meson $(meson --version)"
  echo "ninja $(ninja --version)"
  nasm -v
  echo
  echo "## FFmpeg configure（iphoneos-arm64；模拟器切片只有 --arch / --cpu / -target / -isysroot 不同）"
  printf '%q ' "${FF_CONFIGURE_DEVICE[@]}" | sed "s#$WORK/prefix/[a-z0-9_-]*#<prefix>#g; s#$(dirname "$CLANG")/#<xcode>/#g"
  echo
  echo
  for entry in "${SLICES[@]}"; do
    slice=${entry%% *}
    echo "## ${slice}：mpv 实际启用的特性（config.h 中为 1 的 HAVE_*）"
    sed -n 's/^#define HAVE_\([A-Z0-9_]*\) 1$/\1/p' "$WORK/build/$slice/mpv/config.h" | tr 'A-Z_' 'a-z-' | sort | tr '\n' ' '
    echo
    echo "## ${slice}：依赖的系统库与框架"
    tr '\n' ' ' < "$WORK/build/$slice/mpv.needed"
    echo
    echo
  done
  echo "## mpv meson 选项（gpl / libmpv / cplayer 与显式开启的特性；其余为 auto，被 --auto-features=disabled 关闭）"
  python3 - "$WORK/build/iphoneos-arm64/mpv/meson-info/intro-buildoptions.json" <<'PY'
import json, sys
for o in json.load(open(sys.argv[1])):
    if o["section"] == "user" and o["value"] not in ("auto",):
        print(f'{o["name"]}={o["value"]}')
PY
} > "$PKG/BUILD_INFO.txt"

# zip：固定时间戳与权限、按名称排序（xcframework 的目录结构无符号链接）。
find "$WORK/pkg" -exec touch -h -t 200001010000 {} +
rm -f "$OUT/$TAG.zip" "$OUT/$TAG-sources.tar"
(cd "$WORK/pkg" && find "$TAG" | LC_ALL=C sort | zip -q -X -@ "$OUT/$TAG.zip")

SRCPKG=$WORK/srcpkg/$TAG-sources
rm -rf "$WORK/srcpkg"; mkdir -p "$SRCPKG/tarballs" "$SRCPKG/build-scripts"
while IFS=$'\t' read -r name version license url sha file; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  cp "$DL/$file" "$SRCPKG/tarballs/"
done < "$HERE/sources.tsv"
cp -R "$HERE"/. "$SRCPKG/build-scripts/"
[[ -f "$HERE/../LICENSE" ]] && cp "$HERE/../LICENSE" "$SRCPKG/LICENSE"
cp -R "$PKG/licenses" "$SRCPKG/licenses"
cp "$PKG/BUILD_INFO.txt" "$SRCPKG/"
# 可复现的 tar（GNU tar：固定排序、属主与时间；PR 构建与 Release 的源码包逐字节相同）。
# BUILD_INFO.txt 含 Xcode / SDK 版本，Xcode 不变时相同。
chmod -R u+rwX,go+rX,go-w "$SRCPKG"
gtar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2000-01-01 00:00Z' --format=gnu \
  -cf "$OUT/$TAG-sources.tar" -C "$WORK/srcpkg" "$TAG-sources"

(cd "$OUT" && shasum -a 256 "$TAG.zip" "$TAG-sources.tar" > SHA256SUMS && cat SHA256SUMS)
ls -lR "$PKG/Mpv.xcframework" "$OUT"
