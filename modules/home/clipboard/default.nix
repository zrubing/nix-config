{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.clipboard;

  cliphistBin = lib.getExe pkgs.cliphist;
  wlPasteBin = lib.getExe' pkgs.wl-clipboard "wl-paste";

  # 剪贴板 watcher / persist 都是会话级长驻进程：挂到 graphical-session.target，
  # 异常退出后自动重拉。三个 niri shell 模块里原来各抄了一份 watcher 和 Mod+V，
  # 统一收到这里，shell 模块只管自己的 bar/键位。
  sessionUnit = description: {
    Unit = {
      Description = description;
      BindsTo = [ "graphical-session.target" ];
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  picker = pkgs.writeShellScriptBin "clipboard-picker" ''
    export PATH="${
      lib.makeBinPath [
        pkgs.cliphist
        pkgs.wl-clipboard
        pkgs.fuzzel
        pkgs.imagemagick
        pkgs.file
        pkgs.coreutils
      ]
    }:$PATH"
    export CLIPHIST_PREVIEW_HEIGHT="${toString cfg.previewHeight}"
    export CLIPHIST_PREVIEW_LINES="${toString cfg.lines}"
    ${builtins.readFile ./picker.sh}
  '';

  # 微信（X11 客户端）的「复制图片」只把 RWTemp 缓存文件的 URI 写进剪贴板，
  # 没有任何 image/* target，按 image/png 取数据的目标一律拿不到东西。
  # 脚本头部有完整的实测 MIME 列表与取舍说明。
  wechatImageBridge = pkgs.writeShellApplication {
    name = "clipboard-wechat-image";
    runtimeInputs = [
      pkgs.wl-clipboard
      pkgs.imagemagick
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = builtins.readFile ./wechat-image.sh;
  };

  # 反方向：微信（X11）读 CLIPBOARD 贴图，而卫星的 Wayland→X11 桥接与聚焦时序绑定，
  # Wayland 里截图后切到微信时它往往还停在上一代 selection 上。脚本头部有完整实测。
  imageToX11Bridge = pkgs.writeShellApplication {
    name = "clipboard-image-to-x11";
    runtimeInputs = [
      pkgs.wl-clipboard
      pkgs.xclip
      pkgs.coreutils
      pkgs.util-linux
      pkgs.gnugrep
    ];
    text = builtins.readFile ./image-to-x11.sh;
  };
in
{
  options.${namespace}.clipboard = with types; {
    enable = mkBoolOpt false "Enable clipboard history (cliphist + fuzzel image previews)";

    wechatImageBridge = mkBoolOpt true ''
      把微信「复制图片」留下的 file:// URI 转成真正的 image/png。

      微信 Linux 4.x 复制图片时只写缓存文件路径，不写像素，导致浏览器 / Feishu /
      GIMP 等按 image/png 取数据的目标 Ctrl+V 无反应，剪贴板历史里也只有一条路径。
    '';

    imageToX11 = mkBoolOpt true ''
      在 X11 的 CLIPBOARD 上维护一个活着的数据 owner，让微信等 X11 程序能粘贴
      Wayland 侧复制的内容（图片、文件 URI、文本，按 image/png > text/uri-list >
      text 的优先级挑一个）。

      xwayland-satellite 0.8.3 的 Wayland→X11 剪贴板桥接走 wl_data_device，只有
      「X11 窗口持有键盘焦点」的那次 selection 才有 data_offer：在 Wayland 里截图、
      切到微信、Ctrl+V 时，卫星手里要么是上一代的 MIME 列表（refused），要么是已失效
      的 offer（0 字节），微信因此认为剪贴板里没有图片。本服务绕过卫星，用 xclip 在
      X11 侧持有同一份字节。
    '';

    previewHeight = mkOption {
      type = ints.positive;
      default = 96;
      description = ''
        图片预览的行高（px）。fuzzel 的条目图标高度等于行高，
        所以这个值同时决定缩略图大小：96 约等于 90px 缩略图。
      '';
    };

    lines = mkOption {
      type = ints.positive;
      default = 6;
      description = "存在图片条目时一屏显示的行数。";
    };
  };

  config = mkIf cfg.enable {
    home.packages = [
      picker
      pkgs.cliphist
      pkgs.wl-clipboard
      pkgs.${namespace}.cliphist-gui
    ];

    systemd.user.services = {
      cliphist-text = sessionUnit "Store text clipboard history" // {
        Service = {
          ExecStart = "${wlPasteBin} --type text --watch ${cliphistBin} store";
          Restart = "on-failure";
          RestartSec = 2;
        };
      };

      cliphist-image = sessionUnit "Store image clipboard history" // {
        Service = {
          ExecStart = "${wlPasteBin} --type image --watch ${cliphistBin} store";
          Restart = "on-failure";
          RestartSec = 2;
        };
      };

      # 用 wl-paste --watch 而不是轮询：它走 data-control，不要求客户端持有键盘
      # 焦点，微信失焦后也能立刻拿到这次复制。xwayland-satellite 的桥接依赖
      # wl_data_device + 键盘 serial，做不到这一点。
      #
      # Restart=always：compositor 重启或 data-control 设备消失时 wl-paste 是
      # 以 0 退出的，on-failure 不会重拉，剪贴板转换会静默停摆。
      wechat-image = mkIf cfg.wechatImageBridge (
        sessionUnit "Turn WeChat copied image URI into image/png"
        // {
          Service = {
            ExecStart = "${wlPasteBin} --type text/uri-list --watch ${lib.getExe wechatImageBridge}";
            Restart = "always";
            RestartSec = 2;
          };
        }
      );

      # 同样用 wl-paste --watch（data-control，不需要焦点）：Wayland 一复制内容，
      # X11 侧立刻出现一个活着的 owner，微信粘贴不再依赖卫星转发。
      # 不带 --type 是刻意的：--type 只会为匹配的那一类触发，纯图片复制和纯文本复制
      # 需要同一个回调，类型由脚本自己按优先级挑。
      image-to-x11 = mkIf cfg.imageToX11 (
        sessionUnit "Mirror Wayland clipboard onto the X11 CLIPBOARD"
        // {
          Service = {
            ExecStart = "${wlPasteBin} --watch ${lib.getExe imageToX11Bridge}";
            # DISPLAY 不在 systemd user 环境里（只有 WAYLAND_DISPLAY），与 fcitx5 /
            # wayle / noctalia 等单元一样显式写成 :0（卫星固定跑在 :0）。
            Environment = [ "DISPLAY=:0" ];
            Restart = "always";
            RestartSec = 2;
          };
        }
      );

      # 微信等 X11 程序的 CLIPBOARD 要经 xwayland-satellite 桥接：卫星先向源程序要
      # TARGETS/数据，源程序慢或卡住时 Wayland 侧读取会整体失败（dsh-tui 每个后端只等
      # 3s，wl-paste/xclip/xsel 全超时就报 "no usable wl-paste / xclip / xsel"）。
      # persist 拿到内容后立刻换自己当 owner，慢读只在它自己进程里做，之后所有读取都走
      # 本地 Wayland source，不再依赖源程序。
      wl-clip-persist = sessionUnit "Persist Wayland clipboard contents" // {
        Service = {
          ExecStart = "${lib.getExe pkgs.wl-clip-persist} --clipboard regular";
          Restart = "on-failure";
          RestartSec = 2;
        };
      };
    };

    # wayle / noctalia / gpui-shell 共用，别再各写一份。
    # Mod+V：预览面板（GTK4 layer-shell，行内缩略图、Enter 复制、Del 删除）。
    programs.niri.settings.binds."Mod+V".action.spawn = [ "cliphist-gui" ];
    # Mod+Shift+V：保留原来的 fuzzel 纯键盘快速选择（文本流更快）。
    programs.niri.settings.binds."Mod+Shift+V".action.spawn = [ "clipboard-picker" ];
  };
}
