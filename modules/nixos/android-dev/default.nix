{ config, lib, pkgs, namespace, ... }:

let
  cfg = config.${namespace}.android-dev;

  # nixpkgs androidenv 的包清单。composeAndroidPackages 的 system-images 会按
  # platformVersions 全量展开（默认 35/36/37 × 类型 × ABI），而模拟器只需要
  # 指定 API 的一个 x86_64 镜像；把 images 裁到只保留模拟器 API，避免为了跑
  # android-36 把 35/37 的 1.7-2.2GB 镜像也拉进来，而且 arm64 镜像在 x86_64
  # 主机上没有 KVM 加速、只能走 TCG。
  repoAll = lib.importJSON "${pkgs.path}/pkgs/development/mobile/androidenv/repo.json";
  repo =
    if cfg.emulator.enable then
      repoAll
      // {
        images = {
          ${cfg.emulator.apiLevel} =
            repoAll.images.${cfg.emulator.apiLevel} or { };
        };
      }
    else
      repoAll;

  # Android SDK 由 androidenv 组合。accept_license 必须在 nixpkgs 实例上打开，
  # 否则 composeAndroidPackages 求值阶段就报 license 未接受。
  android = pkgs.androidenv.composeAndroidPackages {
    # FlClash / Flutter 当前要求：build-tools 35、platform 35/36、NDK（Flutter
    # 3.4x 默认 NDK 27）。
    buildToolsVersions = cfg.buildToolsVersions;
    platformVersions = cfg.platformVersions;
    includeNDK = true;
    # Gradle 插件（sqlite3 等）会按需装 cmake；SDK 只读，必须预先由 nix 提供。
    includeCmake = true;
    cmakeVersions = [ "3.22.1" ];
    ndkVersions = cfg.ndkVersions;
    includeEmulator = cfg.emulator.enable;
    emulatorVersion = cfg.emulator.version;
    includeSystemImages = cfg.emulator.enable;
    systemImageTypes = [ cfg.emulator.systemImageType ];
    abiVersions = [ "x86_64" ];
    includeSources = false;
    inherit repo;
  };

  sdkRoot = "${android.androidsdk}/libexec/android-sdk";
in
{
  options.${namespace}.android-dev = with lib; {
    enable = mkEnableOption "Android/Flutter 构建工具链（SDK、NDK、JDK 17、Gradle、gomobile、apktool）";

    buildToolsVersions = mkOption {
      type = types.listOf types.str;
      default = [ "34.0.0" "35.0.0" "36.0.0" "37.0.0" ];
      description = "androidenv build-tools 版本列表";
    };
    platformVersions = mkOption {
      type = types.listOf types.str;
      default = [ "35" "36" "37" ];
      description = "Android platform（android-XX）版本列表";
    };
    ndkVersions = mkOption {
      type = types.listOf types.str;
      default = [ "27.0.12077973" "28.2.13676358" ];
      description = "NDK 版本列表";
    };

    emulator = {
      enable = mkEnableOption "Android Emulator（KVM 加速，需要 /dev/kvm 与 x86_64 系统镜像）";

      apiLevel = mkOption {
        type = types.str;
        default = "36";
        description = "模拟器 system image 的 API level（android-36 = Android 16）";
      };

      systemImageType = mkOption {
        type = types.enum [
          "google_apis"
          "google_apis_playstore"
          "default"
          "page_size_16kb"
          "android-wear"
        ];
        default = "google_apis";
        description = "模拟器 system image 类型；google_apis 可 root/调试，playstore 带 Play 商店但不可 root";
      };

      version = mkOption {
        type = types.str;
        default = "36.5.11";
        description = "Android Emulator 版本（36.5.11 是 android-sdk-license，更新的 36.6.x 要求额外接受 preview license）";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # androidenv 的固件包是 unfree-like：不声明就拒绝求值。
    nixpkgs.config.android_sdk.accept_license = true;

    environment.systemPackages = with pkgs; [
      # SDK（含 platform-tools、build-tools、platforms、NDK）
      android.androidsdk
      # Flutter 必须取 unstable：nixpkgs 稳定的 3.41.9 自带 Dart 3.11.5，
      # 而 FlClash 源码的 pubspec 依赖 riverpod_generator 4.0.9（要求 Dart
      # ^3.12.0），版本求解直接失败。unstable 的 3.47.x 才够。
      unstable.flutter
      jdk17
      gradle
      # 核心（Clash.Meta）用 gomobile bind 产出 libclash.so
      go
      gomobile
      # 原生构建依赖（Flutter plugin / NDK 工具链）
      clang
      cmake
      ninja
      pkg-config
      # APK 后处理：反编译、重打包、验签
      apktool
      unzip
      which
    ];

    assertions = [
      {
        assertion = !cfg.emulator.enable || pkgs.stdenv.hostPlatform.isx86_64;
        message = "android-dev.emulator 只用 x86_64 系统镜像，需要 x86_64 主机";
      }
      {
        assertion = !cfg.emulator.enable || android.system-images != [ ];
        message = "android-dev.emulator：API ${cfg.emulator.apiLevel} 没有 ${cfg.emulator.systemImageType} x86_64 系统镜像";
      }
    ];

    # 只在 session 里给变量，不写死进 /etc/environment：
    # gradle 会读 ANDROID_HOME，Flutter 会读 ANDROID_SDK_ROOT，缺一个就报
    # "No Android SDK found"。
    environment.sessionVariables = {
      ANDROID_HOME = sdkRoot;
      ANDROID_SDK_ROOT = sdkRoot;
      # cmdline-tools 20 的 avdmanager 按 XDG 把 AVD 写到 ~/.config/.android/avd，
      # 而 emulator 36.5.11 只找 $ANDROID_AVD_HOME / $ANDROID_SDK_HOME/avd /
      # ~/.android/avd，不统一就会建出 AVD 但 emulator 报 Unknown AVD name。
      # 固定在 ~/.android/avd，同时也是 emulator 的默认回退目录。
      ANDROID_AVD_HOME = "\${HOME}/.android/avd";
      JAVA_HOME = "${pkgs.jdk17}";
      GRADLE_USER_HOME = "\${HOME}/.gradle";
      GOBIN = "\${HOME}/go/bin";
      # gomobile bind 需要 CGO 与 NDK 里的 clang
      CGO_ENABLED = "1";
    };

    # Flutter/Gradle 首次构建要写 ~/.gradle 与 SDK 目录；SDK 在 /nix/store 只读，
    # 因此给一份可写的 license 目录，避免 gradle 报 "SDK dir not writable"。
    system.activationScripts.androidSdkLicenses = lib.mkIf cfg.enable ''
      install -d -m 0755 /var/lib/android-sdk
      if [ ! -e /var/lib/android-sdk/licenses ]; then
        install -d -m 0755 /var/lib/android-sdk/licenses
        printf '\n24333f8a63b6825ea9c5514f83c2829b004d1fee' > /var/lib/android-sdk/licenses/android-sdk-license
      fi
    '';

    # 三条踩过的坑，改这个模块前先看：
    #
    # 1. SDK 路径会随每次 nixos 更新换 store 路径。工程的 android/local.properties
    #    里不要写死 sdk.dir，删掉那行让 AGP 回退到本模块给的 ANDROID_HOME。
    # 2. NDK 的 aarch64-linux-androidNN-clang 是个 shell 脚本，内部按 $0 推导
    #    bin_dir 再执行 $bin_dir/clang。给它做软链接（哪怕只为让 bindgen 探测
    #    到头文件）会让它指回自己，形成无限递归：一瞬间几千个 clang 进程，内存
    #    打满后被 OOM 杀，日志里看不出是谁吃的。要 shim 就 exec 真正的
    #    toolchains/llvm/prebuilt/linux-x86_64/bin/clang，并显式给 --target。
    # 3. bindgen 默认走宿主 clang（glibc 头），交叉编译 Android 时会报
    #    gnu/stubs-32.h 缺失。需要设 LIBCLANG_PATH、BINDGEN_EXTRA_CLANG_ARGS、
    #    CC_<triple>、CARGO_TARGET_<TRIPLE>_LINKER 指向 NDK。
    #
    # 模拟器用法（emulator.enable 打开后）：
    #   avdmanager create avd -n pixel36 \
    #     -k 'system-images;android-36;google_apis;x86_64' -d pixel_6
    #   emulator -avd pixel36
    # AVD 落在 ~/.android/avd（用户态）；主机 GPU 渲染异常时可加
    # -gpu swiftshader_indirect。
  };
}
