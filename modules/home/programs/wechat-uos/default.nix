{
  config,
  lib,
  pkgs,
  inputs,
  system,
  namespace,
  ...
}:

let
  cfg = config.${namespace}.programs.wechat;

  # 微信的 FHS 启动器会向整个进程组 export 约 59 条 LD_LIBRARY_PATH（含它自带的
  # glibc 2.44）。微信用 QProcess 拉起的每个外部工具都继承这串路径，凡不是用它那份
  # glibc 编译的程序，动态链接阶段就直接失败：
  #   bash: symbol lookup error: .../glibc-2.44-57/lib/libc.so.6:
  #         undefined symbol: __pointer_chk_guard, version GLIBC_PRIVATE
  # 退出码 127，而微信丢弃子进程的 stdout/stderr，所以整条链路静默失败。
  #
  # 「在文件夹中显示」依赖其中三个工具，全部踩中：
  #   which dde-file-manager / nautilus / dbus-send → 全返回 127，
  #   微信据此认为没有 dbus-send，跳过 org.freedesktop.FileManager1.ShowItems
  #   （这条能定位到具体文件），退回 xdg-open，只打开所在目录。
  #
  # 垫片拿 FHS 自带的 /usr/bin/bash 当解释器：它和那串路径同源，能正常启动；
  # 先清掉 LD_LIBRARY_PATH，再 exec 真正的工具。
  host-tools-shim = pkgs.runCommand "wechat-host-tools-shim" { } ''
    install -d $out/bin

    cat > $out/bin/xdg-open <<'SHIM'
    #!/usr/bin/bash
    # 微信自己那串 LD_LIBRARY_PATH 带着它的 glibc 2.44，任何非同源编译的程序一进
    # 动态链接就报 __pointer_chk_guard / GLIBC_PRIVATE；Qt 那几个变量同理，留着
    # 会把系统程序硬拽到 xcb（XWayland）上跑。
    unset LD_LIBRARY_PATH QT_QPA_PLATFORM QT_QPA_PLATFORMTHEME QT_PLUGIN_PATH QML2_IMPORT_PATH

    # xdg-open 的每个分支（gnome3 / gnome / xfce / generic）都是先试 `gio open`；
    # 沙箱的 /usr/bin 里没有 gio，缺了它只会输出 "no method available"，微信侧
    # 看到的就是 "fail to open with system app"。
    export PATH="${lib.getBin pkgs.glib}/bin:$PATH"

    # gio 靠 XDG_DATA_DIRS 找 .desktop；沙箱里 /usr/share/applications 是空的，
    # 宿主那串值一旦丢失就找不到 writer.desktop / calc.desktop 这些项。
    case ":$XDG_DATA_DIRS:" in
      *:/run/current-system/sw/share:*) ;;
      *) export XDG_DATA_DIRS="/run/current-system/sw/share:$HOME/.nix-profile/share''${XDG_DATA_DIRS:+:$XDG_DATA_DIRS}" ;;
    esac

    exec ${pkgs.xdg-utils}/bin/xdg-open "$@"
    SHIM

    cat > $out/bin/which <<'SHIM'
    #!/usr/bin/bash
    unset LD_LIBRARY_PATH
    exec ${pkgs.which}/bin/which "$@"
    SHIM

    cat > $out/bin/dbus-send <<'SHIM'
    #!/usr/bin/bash
    unset LD_LIBRARY_PATH
    exec ${pkgs.dbus}/bin/dbus-send "$@"
    SHIM

    chmod +x $out/bin/*
  '';

  # 文档默认打开方式：微信 Linux 版没有「文件用系统程序打开」的开关。
  # 点开聊天里的 docx/xlsx/pptx/pdf，客户端会把文件交给内置的 XFilesOfficeReader：
  #   libxfile.so（自有 OOXML 解析 + Skia 光栅化）+ xfile_module.node（Node addon），
  #   页面是 xweb://xfile/XViewer/viewer.html，跑在 RadiumWMPF/runtime/WeChatAppEx 里。
  # 整条链路在进程内完成，不 exec 任何外部程序 —— PATH 垫片拦不到，xdg-mime 也不参与。
  #
  # 客户端只在「这个类型它看不了」时回退到 xdg-open（所以 .et 能直接拉起 WPS；
  # viewer 的报错页还留了个「其他应用打开」按钮）。让 XFile 目录不可用就能稳定触发
  # 这条回退：store 只读删不掉，于是改启动器的 bwrap 挂载表，给该目录挂一个空
  # tmpfs —— 对微信来说等价于目录不存在。
  #
  # 要挂空的是**两个**路径，缺一不可（实测过一次只挂前者的失败）：
  #   /opt/.../files/XFile —— FHS 里的符号链接农场，客户端按 /opt 路径访问时命中；
  #   <app dir>/XFile     —— 真身。`files/wechat` 本身是指向 store 的符号链接，
  #                          客户端用 /proc/self/exe 解析出真身所在目录，再拼
  #                          `../XFile` 直接 mmap libxfile.so，压根不经过 /opt。
  #                          只挂第一层时，maps 里照样能看到 <store>/XFile/libxfile.so。
  # 真身路径在构建期从启动器里现算（rootfs 前缀不同版本会变），算不出来就让构建失败。
  #
  # 代价：聊天里的文件不再有内嵌预览（docx/xlsx/pptx/pdf 全部走系统默认程序），
  # 小程序、内置浏览器不受影响。要恢复内嵌预览，把
  # ${namespace}.programs.wechat.useSystemAppForDocuments 设成 false。
  # 上游依据：https://gist.github.com/Bubbu0129/081d52810020b4cd58a5245ae4d50b34
  wechat-launcher-no-xfile =
    pkgs.runCommand "wechat-uos-launcher-no-xfile"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
        ];
      }
      ''
        install -d $out/bin
        cp ${pkgs.unstable.wechat-uos}/bin/wechat-uos $out/bin/wechat-uos
        chmod +x $out/bin/wechat-uos

        # 启动器是 buildFHSEnv 生成的纯文本脚本，这里只动 bwrap 的挂载表。
        # 上游一改结构就立刻构建失败，不留下「看着加了、其实没挂空」的假象。
        grep -qF 'x11_args+=(--tmpfs /tmp/.X11-unix)' $out/bin/wechat-uos || {
          echo "wechat-uos 启动器结构变了：找不到 --tmpfs /tmp/.X11-unix 这一行" >&2
          exit 1
        }

        rootfs=$(grep -oE '/nix/store/[a-z0-9]{32}-wechat-uos-[^/]*-fhsenv-rootfs' $out/bin/wechat-uos | head -n1)
        if [ -z "$rootfs" ]; then
          echo "wechat-uos 启动器结构变了：找不到 -fhsenv-rootfs 路径" >&2
          exit 1
        fi
        appdir=$(dirname "$(readlink -f "$rootfs/opt/apps/com.tencent.wechat/files/wechat")")
        if [ ! -d "$appdir/XFile" ]; then
          echo "XFile 真身目录不存在：$appdir/XFile" >&2
          exit 1
        fi

        sed -i \
          "s|x11_args+=(--tmpfs /tmp/.X11-unix)|x11_args+=(--tmpfs /tmp/.X11-unix --tmpfs /opt/apps/com.tencent.wechat/files/XFile --tmpfs $appdir/XFile)|" \
          $out/bin/wechat-uos
      '';

  wechat-launcher =
    if cfg.useSystemAppForDocuments then wechat-launcher-no-xfile else pkgs.unstable.wechat-uos;

  wechat-wrapper = pkgs.writeShellScriptBin "wechat-wrapper" ''
    export QT_QPA_PLATFORM=xcb

    # 不要在这里覆盖 QT_AUTO_SCREEN_SCALE_FACTOR。NixOS 侧已经统一设成 "0"
    # （modules/nixos/desktop/niri/xwayland-conf.nix：让 Xft.dpi 控制字号），
    # 而这个 wrapper 以前又把它设回 1，使微信成为全系统唯一走 Qt5 整数自动缩放
    # 的应用 —— 168/96 = 1.75 会被取整成 2，跟卫星实际使用的 1.75 对不上。
    # 注：这不是"窗口首次打开超高"的原因（那个是 xwayland-satellite 的 size
    # hints 单位错误，见 overlays/xwayland-satellite）；去掉这个变量后窗口
    # 请求值一个字节都没变。改这里只是消除与全局约定不一致的那处覆盖。

    # 与当前系统全局 fcitx 环境保持一致，避免 WeChat 在 XWayland 下拿到不兼容的 IME 变量
    export QT_IM_MODULE=fcitx
    export GTK_IM_MODULE=fcitx
    export XMODIFIERS="@im=fcitx"

    # FHS 环境里的 /etc/profile 只往 PATH 前面插目录，不清空，垫片目录会保留；
    # 而 FHS 的 /usr/bin 里没有 xdg-open/which/dbus-send，所以都会命中垫片。
    export PATH="${host-tools-shim}/bin:$PATH"

    exec ${wechat-launcher}/bin/wechat-uos "$@"
  '';
in
{
  # 两个选项必须写在同一个动态属性下：同一 attrset 里出现两个
  # `options.${namespace}` 会被 Nix 判成 dynamic attribute 重复定义。
  options.${namespace}.programs.wechat = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable WeChat wrapper and desktop entry.";
    };

    useSystemAppForDocuments = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        隐藏内置文档预览器（XFile），让聊天里的 docx/xlsx/pptx/pdf 交给 XDG 默认程序
        （本机是 LibreOffice / sioyek）打开。代价是失去聊天内嵌预览。
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      wechat-wrapper
    ];

    xdg.desktopEntries.wechat = {
      name = "微信";
      genericName = "WeChat";
      startupNotify = true;
      exec = "${wechat-wrapper}/bin/wechat-wrapper %U";
      icon = "com.tencent.wechat";
      type = "Application";
      terminal = false;
      categories = [
        "Network"
        "InstantMessaging"
      ];
    };
  };
}
