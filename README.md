# Tsumugi-libmpv

[Tsumugi](https://github.com/Shiroha23/Tsumugi) 使用的 libmpv / FFmpeg 原生库构建：全部从正式发布版源码编译，每个 Release 附对应源码。

## 用途

Tsumugi 的视频播放基于 libmpv。本仓库提供它随包分发的 libmpv：

| 平台 | 产物 | 状态 |
|---|---|---|
| Windows x64 | `libmpv-2.dll`（静态链接 FFmpeg 及全部依赖，只依赖 Windows 系统 DLL） | 可用 |
| Android（arm64-v8a / armeabi-v7a / x86_64 / x86，API 24+） | `lib/<ABI>/libmpv.so`（静态链接 FFmpeg 及全部依赖，只依赖 Android 系统库）与 `lib/<ABI>/libmediakitandroidhelper.so`（media_kit 的辅助库） | 可用 |
| iOS 15.0+（设备 arm64；模拟器 arm64 / x86_64） | `Mpv.xcframework`（`Mpv.framework` 动态库，静态链接 FFmpeg 及全部依赖，只依赖 iOS 系统库与系统框架） | 可用 |

Tsumugi 按固定的 Release 地址与 sha256 下载并校验产物。

## 构建

Windows：在 Linux x86_64（CI 为 Ubuntu 24.04）上用 llvm-mingw（UCRT）交叉编译。工具链由脚本按 `windows/toolchain.tsv`
下载并校验 sha256，宿主上只需要 meson、ninja、nasm、pkg-config、python3、curl、xz、zip 与 binutils。

```sh
sudo apt-get install nasm pkg-config python3-venv curl xz-utils zip binutils
python3 -m venv venv && venv/bin/pip install meson==1.6.1 ninja==1.11.1.3 && export PATH=$PWD/venv/bin:$PATH
bash windows/build.sh <工作目录> <输出目录>
```

- `windows/sources.tsv`：全部组件的版本、许可证、下载地址与 sha256；脚本只用校验通过的源码包。
- `windows/toolchain.tsv`：交叉编译工具链的版本、下载地址与 sha256。
- `windows/patches/`：对上游发布包的补丁（每个文件开头写明原因），按文件名前缀应用到对应组件：
  - `mpv-0.42.0-d3d11-helpers-for-d3d-hwaccel.patch`：只开 `d3d-hwaccel` 时补编 `d3d11_helpers.c`（否则链接失败）。
  - `ffmpeg-8.1.3-no-env-http-proxy.patch`：FFmpeg 的 http 协议不从环境变量 `http_proxy` 取代理（Tsumugi 的播放器只连接本地媒体代理）。
- `windows/licenses/`：静态链接进 DLL 的工具链运行库的许可证文本。
- `windows/build.sh`：配置与编译步骤，最后检查许可证（FFmpeg 必须是 LGPL、不含 GPL / nonfree 组件，mpv 以 `-Dgpl=false` 构建）
  和导入表（只允许 Windows 系统 DLL）。
- 输出 `<TAG>.zip`（`libmpv-2.dll`、`libmpv.dll.a`、`include/*.h`、`licenses/`、`BUILD_INFO.txt`）、`<TAG>-sources.tar`
  （对应源码：`tarballs/` 全部源码发布包、`build-scripts/`、`licenses/`、`LICENSE`、`BUILD_INFO.txt`）与 `SHA256SUMS`。
- 从源码包重新构建：解开 `<TAG>-sources.tar` 后运行 `build-scripts/build.sh <工作目录> <输出目录>`，脚本优先使用包内的 `tarballs/`
  （同样校验 sha256）；交叉工具链仍按 `build-scripts/toolchain.tsv` 下载（或预先放入 `<工作目录>/dl/`）。

Android：在 Linux x86_64（CI 为 Ubuntu 24.04）上用 Android NDK 交叉编译四种架构。NDK 由脚本按 `android/toolchain.tsv`
下载并校验 sha256，宿主上只需要 meson、ninja、nasm、pkg-config、python3、curl、unzip、xz 与 zip。

```sh
sudo apt-get install nasm pkg-config python3-venv curl unzip xz-utils zip
python3 -m venv venv && venv/bin/pip install meson==1.6.1 ninja==1.11.1.3 && export PATH=$PWD/venv/bin:$PATH
bash android/build.sh <工作目录> <输出目录>
```

- `android/sources.tsv`：与 Windows 相同版本的 mpv / FFmpeg / 依赖（zlib 用 Android 系统库），外加
  media-kit-android-helper（`libmediakitandroidhelper.so` 的源文件，MIT）。
- `android/patches/`：
  - `ffmpeg-8.1.3-no-env-http-proxy.patch`：与 Windows 相同。
  - `mpv-0.42.0-lavc-set-java-vm.patch`：导出 media_kit 需要的 `mpv_lavc_set_java_vm`（FFmpeg 静态链接时把 JavaVM 交给 libavcodec）。
- `android/licenses/llvm-runtime.txt`：静态链接进 .so 的 NDK LLVM 运行库（libc++ / libc++abi / libunwind / compiler-rt）的许可证。
- `android/build.sh`：每个架构检查 FFmpeg 许可证（LGPL v3+，无 GPL / nonfree）与 mpv `-Dgpl=false`、SONAME、依赖库（只允许
  Android 系统库）、无文本重定位、16 KB 页对齐，以及 media_kit 经 FFI 查找的导出符号。
- 输出 `<TAG>.zip`（`lib/<ABI>/libmpv.so`、`lib/<ABI>/libmediakitandroidhelper.so`、`include/mpv/*.h`、`licenses/`、
  `BUILD_INFO.txt`）、`<TAG>-sources.tar` 与 `SHA256SUMS`，源码包的用法与 Windows 相同。

iOS：在 macOS（CI 为 macos-26，Xcode 版本固定在 `.github/workflows/ios.yml`）上用 Xcode 的 clang 构建三个切片
（设备 arm64、模拟器 arm64 与 x86_64），模拟器两个架构合成通用二进制后与设备切片组成 xcframework。
宿主上需要 Xcode、meson、ninja、nasm、pkg-config、GNU tar（`gtar`）、python3、curl、xz 与 zip。

```sh
brew install nasm pkgconf gnu-tar
python3 -m venv venv && venv/bin/pip install meson==1.6.1 ninja==1.11.1.3 && export PATH=$PWD/venv/bin:$PATH
bash ios/build.sh <工作目录> <输出目录>
```

- `ios/sources.tsv`：与 Windows / Android 相同版本的 mpv / FFmpeg / 依赖（zlib 用 iOS SDK 的系统库）。
- `ios/patches/`：
  - `ffmpeg-8.1.3-no-env-http-proxy.patch`：与 Windows 相同。
  - `ffmpeg-8.1.3-ios-videotoolbox-high-bit-depth-bgra.patch`：VideoToolbox 硬解高于 8 位的视频时输出 BGRA
    （iOS 的 OpenGL ES 互操作没有 16 位纹理，否则黑屏）。
- `ios/licenses/llvm-runtime.txt`：clang 静态链接的 compiler-rt 内建函数库的许可证（libc++ 用系统库）。
- `ios/build.sh`：每个切片检查 FFmpeg 许可证（LGPL v3+，无 GPL / nonfree）与 mpv `-Dgpl=false`、平台与最低版本、
  安装名（`@rpath/Mpv.framework/Mpv`）、依赖（只允许 `/usr/lib` 与系统框架）、只导出 `mpv_*` 符号，以及 mpv 实际启用的
  OpenGL ES / VideoToolbox 互操作（`ios-gl`）与 AudioUnit。字幕字体用 libass 的 CoreText 字体提供者（系统字体）。
- 输出 `<TAG>.zip`（`Mpv.xcframework/`、`include/mpv/*.h`、`licenses/`、`BUILD_INFO.txt`）、`<TAG>-sources.tar` 与
  `SHA256SUMS`，源码包的用法与 Windows 相同（不需要另外下载工具链）。

## 发布

- 标签形如 `libmpv-win-<mpv 版本>-ff<FFmpeg 版本>-r<修订号>` / `libmpv-android-…` / `libmpv-ios-…`，
  分别取自 `windows/VERSION` / `android/VERSION` / `ios/VERSION`。
- 由 GitHub Actions（`.github/workflows/windows.yml` / `android.yml` / `ios.yml`，手动运行）在 `main` 上构建并发布，附构建来源证明
  （`gh attestation verify <文件> --repo Shiroha23/Tsumugi-libmpv`）。
- 发布只增不改（不可变 Release）：任何组件更新或构建改动都递增修订号，发新的 Release。

## 许可证

- 本仓库的构建脚本：GPL-3.0-or-later（见 `LICENSE`）。
- 产物：mpv 为 LGPL-2.1-or-later，FFmpeg 为 LGPL-3.0-or-later；其余组件的许可证见 `windows/sources.tsv`，
  许可证全文与版权声明随源码包中的各组件源码提供。静态链接进 DLL 的工具链运行库（mingw-w64 CRT 与 winpthreads、
  LLVM 的 libc++ / libunwind / compiler-rt）为宽松许可证，版本见 `BUILD_INFO.txt`。Android 的 `libmediakitandroidhelper.so`
  为 MIT（media-kit-android-helper），静态链接的 NDK libc++ 等为 Apache-2.0 WITH LLVM-exception。iOS 的 Mpv.framework
  静态链接 clang 的 compiler-rt 内建函数库（Apache-2.0 WITH LLVM-exception），libc++ 等用 iOS 系统库。
