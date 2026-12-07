{
  config,
  lib,
  pkgs,
  namespace,
  inputs,
  ...
}:
with lib;
with lib.${namespace};
let
  hm = config.lib;
  cfg = config.${namespace}.desktop.niri;
  inherit (config.lib.niri) actions;
in
{
  options.${namespace}.desktop = {
    niri = with types; {
      enable = mkBoolOpt false "Enable niri config";
    };

    # ── 输出（显示器）配置：全仓库唯一来源 ──
    # 常规的每屏 scale / mode / position，不是 mixed-DPI workaround。
    # X11 只有一个全局 scale，混合 DPI 的处理在 xwayland-satellite 侧
    # （补丁取所有输出 scale 的最大值，见 overlays/xwayland-satellite）。
    # wayle / noctalia / gpui-shell 三个 niri 配置模块共用这一份；
    # x11Scale 由它派生，供 Xft.dpi 使用（见 modules/home/xwayland-conf）。
    outputs = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          scale = mkOption {
            type = types.float;
            description = "Wayland scale。X11 全局 scale 取所有输出里的最大值。";
          };
          mode = mkOption {
            type = types.submodule {
              options = {
                width = mkOption { type = types.int; };
                height = mkOption { type = types.int; };
                refresh = mkOption { type = types.float; };
              };
            };
          };
          position = mkOption {
            type = types.submodule {
              options = {
                x = mkOption { type = types.int; };
                y = mkOption { type = types.int; };
              };
            };
          };
        };
      });
      default = {
        "eDP-1" = {
          scale = 1.75;
          mode = {
            width = 2880;
            height = 1800;
            refresh = 120.003;
          };
          position = {
            x = 0;
            y = 0;
          };
        };
        "HDMI-A-1" = {
          scale = 1.0;
          mode = {
            width = 1920;
            height = 1080;
            refresh = 60.0;
          };
          position = {
            x = -1920;
            y = 0;
          };
        };
      };
      description = "niri 输出（显示器）配置。";
    };

    x11Scale = mkOption {
      type = types.float;
      readOnly = true;
      default = foldl' max 0.0 (map (o: o.scale) (attrValues config.${namespace}.desktop.outputs));
      defaultText = literalExpression "max(outputs.*.scale)";
      description = ''
        xwayland-satellite 实际使用的 X11 全局 scale（补丁取所有输出 scale 的最大值）。
        所有需要跟 X11 像素空间对齐的地方都从这里取，不要各写一份字面量。
      '';
    };

    # ── 锁屏命令：全仓库唯一来源 ──
    # idle 守护（hypridle）和 shell 都从这里取，不再各自写死一套。
    # 默认是独立锁屏器；shell 自带锁屏时由那个模块覆盖成自己的 IPC 命令
    # （见 modules/home/noctalia），避免两个锁面抢 ext-session-lock。
    lockCommand = mkOption {
      type = types.str;
      default = "${pkgs.swaylock-effects}/bin/swaylock -f";
      description = "锁屏命令。shell 自带锁屏时由其模块覆盖。";
    };
  };

  config = mkIf cfg.enable {
    services.xwayland-satellite.enable = true;

    ${namespace} = {
      # 剪贴板历史（cliphist + fuzzel 图片预览）与 Mod+V 的唯一来源，
      # watcher 也是它托管，不再由各 shell 模块各自 spawn。
      clipboard.enable = true;
      #copyq.enable = true;
      yazi.enable = true;
      fileManager.program = "thunar";
      #xdg-portal.enable = true;
      linux.desktop = {
        enable = true;
        type = "niri";
      };

      hypridle.enable = true;

      # niri-flake.enable 目前是空壳（见 modules/home/niri-flake），保留仅为兼容，
      # xwayland-satellite 的包来源已改为 overlays/xwayland-satellite。
      niri-flake.enable = true;

    };
    home.packages = with pkgs; [
      # Mod+G / Mod+Shift+G 两个切换器（brave-tab-switcher-v2 由同一个包提供）。
      pkgs.${namespace}.niri-fuzzel-switcher

      swappy
      slurp

      xrdb
      papirus-icon-theme
    ];

    # niri-flake 默认装它自己那份 niri-stable（源码 + 我们的 pkgs 编译）：
    # 本仓的 `nixpkgs` channel 钉在 2025-08，那份构建早已被 cache.nixos.org
    # GC，每次 switch 都要现场编 niri（Rust，十几分钟）。改用 nixpkgs-unstable
    # 通道的 niri（= 系统里正在跑的那份 26.04），命中二进制缓存，
    # 顺带避免 home 与 system 装两份不同版本的 niri。
    programs.niri.package = pkgs.unstable.niri;

    # ── niri 配置的唯一来源 ──
    # 输出/layout/工作区/输入/窗口规则/keybind 全部在这里；wayle、noctalia、
    # gpui-shell 只声明各自的 shell 进程与 IPC 快捷键，不再各抄一份——
    # 抄三份的后果是工作区归属会漂（DSH PWA 规则就只在 wayle 那份里）。
    programs.niri.settings = {
      # 输出配置的唯一来源（含每屏 scale/mode/position、X11 全局 scale 的推导）：
      # modules/home/niri 的 internal.desktop.outputs。
      outputs = config.${namespace}.desktop.outputs;

      layout = {
        always-center-single-column = true;
        default-column-display = "tabbed";
        tab-indicator.hide-when-single-tab = true;
      };

      # 命名工作区（按 key 排序，用 name 属性指定实际名称）
      # open-on-output 把四个工作区钉死在主屏：不钉的话，外接屏插上后新窗口
      # 会在那台屏上再建一份同名工作区，拔掉时 niri 把工作区搬回来、索引重排，
      # 窗口就"漂"到别的工作区了。
      workspaces = {
        "01-web" = {
          name = "web";
          open-on-output = "eDP-1";
        };
        "02-code" = {
          name = "code";
          open-on-output = "eDP-1";
        };
        "03-db" = {
          name = "db";
          open-on-output = "eDP-1";
        };
        "04-chat" = {
          name = "chat";
          open-on-output = "eDP-1";
        };
      };

      environment = {
        DISPLAY = ":0";
      };

      input = {
        keyboard = {
          xkb.options = "compose:ralt,ctrl:nocaps";
          repeat-delay = 500;
          repeat-rate = 30;
        };
        touchpad = {
          tap = true;
          natural-scroll = true;
          scroll-method = "two-finger";
          disabled-on-external-mouse = false;
        };
        warp-mouse-to-focus.enable = true;
        focus-follows-mouse.max-scroll-amount = "0%";
        # 电源键交给 logind（handle-power-key=suspend），niri 不接管。
        power-key-handling.enable = false;
      };

      # 窗口规则：自动打开到特定工作区
      # 规则按出现顺序处理，窗口匹配「任一 match」即命中，故 DSH 专属规则必须排在
      # 下面通用 Brave 规则之前，否则会先被 open-on-workspace "web" 吃掉。
      window-rules = [
        # ── DeepSeek Harness → 主屏 2 号工作区（code，在 eDP-1）──
        # 实际窗口是用户安装的 Brave PWA（~/.local/share/applications/
        # brave-mflgmgongdiagiiahbbfmnimbhanechd-Default.desktop，brave
        # --profile-directory=Default --app-id=...）：PWA 窗口由主 Brave 实例接管，
        # app-id 由 Brave 自己生成成 brave-<hash>-<profile>，命令行 --class 不生效。
        # 用命名工作区而不是 open-on-output：命名工作区固定在它所在的输出上，
        # 窗口落到 code 即主屏 2 号工作区，不受当前聚焦在哪块屏影响。
        # 重装 PWA 或换 URL 会换 hash，用 `niri msg pick-window` 复核后同步这里。
        {
          matches = [
            { app-id = "^brave-mflgmgongdiagiiahbbfmnimbhanechd-Default$"; }
          ];
          open-on-workspace = "code";
        }
        # ── X11 应用锁定到主屏（eDP-1）──
        # X11 全局 scale 取最大值 1.75，所以 X11 应用在 HDMI-A-1（scale 1.0）上
        # 尺寸与 Wayland 应用一致，只是会被 niri 按 1.75→1.0 降采样而发虚；
        # 锁到 eDP-1 才能 1:1 像素映射。属画质偏好，不是尺寸正确性问题。
        # 通过 is-window-rule 无法直接匹配 X11，这里按已知的 X11 app-id 来锁定。
        {
          matches = [
            { app-id = "^DBeaver$"; }
            { app-id = "^org\\.eclipse\\.platform$"; }
            { app-id = "^jetbrains-"; }
            { app-id = "^sun-awt-X11"; }
          ];
          open-on-workspace = "db";
          open-on-output = "eDP-1";
        }
        {
          matches = [
            { app-id = "^[Bb]rave-browser$"; }
            { app-id = "^org\\.mozilla\\.firefox$"; }
            { app-id = "^firefox$"; }
            { app-id = "^CherryStudio$"; }
          ];
          open-on-workspace = "web";
        }
        {
          matches = [
            { app-id = "^Emacs$"; }
            { app-id = "^org\\.gnome\\.Builder$"; }
            { app-id = "^code\\.oss$"; }
            { app-id = "^com\\.vscode$"; }
            { app-id = "^com\\.mitchellh\\.ghostty$"; }
          ];
          open-on-workspace = "code";
        }
        {
          matches = [
            { app-id = "^Bytedance-feishu$"; }
            { app-id = "^org\\.telegram\\.desktop$"; }
            { app-id = "^wechat$"; }
            { app-id = "^Slack$"; }
          ];
          open-on-workspace = "chat";
        }
      ];

      binds = {
        "Mod+Shift+Slash".action = actions.show-hotkey-overlay;
        "Mod+W".action = actions.toggle-column-tabbed-display;
        "Mod+Return".action = {
          spawn =
            if config.${namespace}.terminal == "ghostty" then
              [
                "ghostty"
              ]
            else
              [
                config.${namespace}.terminal
                "-e"
                config.${namespace}.shell.enable
              ];
        };
        "Mod+D".action = {
          spawn = [ "fuzzel" ];
        };
        "Mod+O".action = {
          spawn = [ "fuzzel-file-chooser" ];
        };
        "Mod+X".action = {
          # 连 emacs.service daemon（emacsclient --create-frame），不要开独立 emacs；
          # 否则会和 daemon 抢 "server" socket，导致 doom 报 server-start 冲突、kubed 的 e 开错窗口。
          # -a '' 在 daemon 未起时自动拉起 emacs 作为兜底。
          spawn = [ "emacsclient" "--create-frame" "-a" "" ];
        };
        "Mod+G".action = {
          spawn = [ "niri-fuzzel-switcher-v3" ];
        };
        "Mod+Shift+G".action = {
          spawn = [ "brave-tab-switcher-v2" ];
        };
        "Super+Alt+L".action = {
          spawn = [
            "loginctl"
            "lock-session"
          ];
        };
        "Mod+Shift+A".action = {
          spawn = [
            "bash"
            "-c"
            "grim -g \"$(slurp)\" - | swappy -f -"
          ];
        };
        "Mod+Shift+B".action = {
          spawn = [ "wl-ocr" ];
        };

        "XF86AudioMicMute".action = {
          spawn = [
            "wpctl"
            "set-mute"
            "@DEFAULT_AUDIO_SOURCE@"
            "toggle"
          ];
        };
        "XF86MonBrightnessUp".action = {
          spawn = [
            "brightnessctl"
            "set"
            "5%+"
          ];
        };
        "XF86MonBrightnessdown".action = {
          spawn = [
            "brightnessctl"
            "set"
            "5%-"
          ];
        };
        "XF86AudioLowerVolume".action = {
          spawn = [
            "wpctl"
            "set-volume"
            "@DEFAULT_AUDIO_SINK@"
            "5%-"
          ];
        };
        "XF86AudioRaiseVolume".action = {
          spawn = [
            "wpctl"
            "set-volume"
            "@DEFAULT_AUDIO_SINK@"
            "5%+"
          ];
        };
        "XF86AudioMute".action = {
          spawn = [
            "wpctl"
            "set-mute"
            "@DEFAULT_AUDIO_SINK@"
            "toggle"
          ];
        };

        "Mod+Shift+Q".action = actions.close-window;
        "Mod+Left".action = actions.focus-column-left;
        "Mod+Down".action = actions.focus-window-down;
        "Mod+Up".action = actions.focus-window-up;
        "Mod+Right".action = actions.focus-column-right;
        "Mod+H".action = actions.focus-column-left;
        "Mod+J".action = actions.focus-window-down;
        "Mod+K".action = actions.focus-window-up;
        "Mod+L".action = actions.focus-column-right;
        "Mod+Ctrl+Left".action = actions.move-column-left;
        "Mod+Ctrl+Down".action = actions.move-window-down;
        "Mod+Ctrl+Up".action = actions.move-window-up;
        "Mod+Ctrl+Right".action = actions.move-column-right;
        "Mod+Ctrl+H".action = actions.move-column-left;
        "Mod+Ctrl+J".action = actions.move-window-down;
        "Mod+Ctrl+K".action = actions.move-window-up;
        "Mod+Ctrl+L".action = actions.move-column-right;
        "Mod+Home".action = actions.focus-column-first;
        "Mod+End".action = actions.focus-column-last;
        "Mod+Ctrl+Home".action = actions.move-column-to-first;
        "Mod+Ctrl+End".action = actions.move-column-to-last;
        "Mod+Shift+Left".action = actions.focus-monitor-left;
        "Mod+Shift+Down".action = actions.focus-monitor-down;
        "Mod+Shift+Up".action = actions.focus-monitor-up;
        "Mod+Shift+Right".action = actions.focus-monitor-right;
        "Mod+Shift+H".action = actions.focus-monitor-left;
        "Mod+Shift+J".action = actions.focus-monitor-down;
        "Mod+Shift+K".action = actions.focus-monitor-up;
        "Mod+Shift+L".action = actions.focus-monitor-right;
        "Mod+Shift+Ctrl+Left".action = actions.move-column-to-monitor-left;
        "Mod+Shift+Ctrl+Down".action = actions.move-column-to-monitor-down;
        "Mod+Shift+Ctrl+Up".action = actions.move-column-to-monitor-up;
        "Mod+Shift+Ctrl+Right".action = actions.move-column-to-monitor-right;
        "Mod+Shift+Ctrl+H".action = actions.move-column-to-monitor-left;
        "Mod+Shift+Ctrl+J".action = actions.move-column-to-monitor-down;
        "Mod+Shift+Ctrl+K".action = actions.move-column-to-monitor-up;
        "Mod+Shift+Ctrl+L".action = actions.move-column-to-monitor-right;
        "Mod+Page_Down".action = actions.focus-workspace-down;
        "Mod+Page_Up".action = actions.focus-workspace-up;
        "Mod+U".action = actions.focus-workspace-down;
        "Mod+I".action = actions.focus-workspace-up;
        "Mod+Ctrl+Page_Down".action = {
          move-column-to-workspace = "down";
        };
        "Mod+Ctrl+Page_Up".action = {
          move-column-to-workspace = "up";
        };
        "Mod+Ctrl+U".action = {
          move-column-to-workspace = "down";
        };
        "Mod+Ctrl+I".action = {
          move-column-to-workspace = "up";
        };
        "Mod+Shift+Page_Down".action = actions.move-workspace-down;
        "Mod+Shift+Page_Up".action = actions.move-workspace-up;
        "Mod+Shift+U".action = actions.move-workspace-down;
        "Mod+Shift+I".action = actions.move-workspace-up;
        "Mod+WheelScrollDown".action = actions.focus-workspace-down;
        "Mod+WheelScrollUp".action = actions.focus-workspace-up;
        "Mod+Ctrl+WheelScrollDown".action = {
          move-column-to-workspace = "down";
        };
        "Mod+Ctrl+WheelScrollUp".action = {
          move-column-to-workspace = "up";
        };
        "Mod+WheelScrollRight".action = actions.focus-column-right;
        "Mod+WheelScrollLeft".action = actions.focus-column-left;
        "Mod+Ctrl+WheelScrollRight".action = actions.move-column-right;
        "Mod+Ctrl+WheelScrollLeft".action = actions.move-column-left;
        "Mod+Shift+WheelScrollDown".action = actions.focus-column-right;
        "Mod+Shift+WheelScrollUp".action = actions.focus-column-left;
        "Mod+Ctrl+Shift+WheelScrollDown".action = actions.move-column-right;
        "Mod+Ctrl+Shift+WheelScrollUp".action = actions.move-column-left;
        "Mod+1".action = {
          focus-workspace = "web";
        };
        "Mod+2".action = {
          focus-workspace = "code";
        };
        "Mod+3".action = {
          focus-workspace = "db";
        };
        "Mod+4".action = {
          focus-workspace = "chat";
        };
        "Mod+5".action = {
          focus-workspace = 5;
        };
        "Mod+6".action = {
          focus-workspace = 6;
        };
        "Mod+7".action = {
          focus-workspace = 7;
        };
        "Mod+8".action = {
          focus-workspace = 8;
        };
        "Mod+9".action = {
          focus-workspace = 9;
        };
        "Mod+Ctrl+1".action = {
          move-column-to-workspace = "web";
        };
        "Mod+Ctrl+2".action = {
          move-column-to-workspace = "code";
        };
        "Mod+Ctrl+3".action = {
          move-column-to-workspace = "db";
        };
        "Mod+Ctrl+4".action = {
          move-column-to-workspace = "chat";
        };
        "Mod+Ctrl+5".action = {
          move-column-to-workspace = 5;
        };
        "Mod+Ctrl+6".action = {
          move-column-to-workspace = 6;
        };
        "Mod+Ctrl+7".action = {
          move-column-to-workspace = 7;
        };
        "Mod+Ctrl+8".action = {
          move-column-to-workspace = 8;
        };
        "Mod+Ctrl+9".action = {
          move-column-to-workspace = 9;
        };
        "Mod+Comma".action = actions.consume-window-into-column;
        "Mod+Period".action = actions.expel-window-from-column;
        "Mod+BracketLeft".action = actions.consume-or-expel-window-left;
        "Mod+BracketRight".action = actions.consume-or-expel-window-right;
        "Mod+R".action = actions.switch-preset-column-width;
        "Mod+Shift+R".action = actions.switch-preset-window-height;
        "Mod+Ctrl+R".action = actions.reset-window-height;
        "Mod+M".action = actions.maximize-column;
        "Mod+F".action = actions.fullscreen-window;
        "Mod+C".action = actions.center-column;
        "Mod+Minus".action = {
          set-column-width = "-10%";
        };
        "Mod+Equal".action = {
          set-column-width = "+10%";
        };
        "Mod+Shift+Minus".action = {
          set-window-height = "-10%";
        };
        "Mod+Shift+Equal".action = {
          set-window-height = "+10%";
        };
        "Mod+Space".action = actions.toggle-window-floating;
        "Print".action = {
          spawn = [
            "grim"
            "-"
          ];
        };
        "Ctrl+Print".action = {
          spawn = [
            "bash"
            "-c"
            "grim -o \"$(niri msg outputs | jq -r '.[0].name')\" -"
          ];
        };
        "Alt+Print".action = {
          spawn = [
            "bash"
            "-c"
            "grim -g \"$(slurp)\" -"
          ];
        };
        "Mod+Shift+E".action = actions.quit;
        "Mod+Shift+P".action = actions.power-off-monitors;
      };
    };
  };
}
