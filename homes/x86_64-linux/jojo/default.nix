{ lib, config, pkgs, namespace, inputs, ... }:
let
  lowBatteryScript = pkgs.writeShellApplication {
    name = "low-battery-notify";
    runtimeInputs = with pkgs; [ libnotify coreutils ];
    text = ''
      set -euo pipefail

      CAPACITY_FILE="/sys/class/power_supply/BAT0/capacity"
      STATUS_FILE="/sys/class/power_supply/BAT0/status"
      THRESHOLD=15
      MARKER_DIR="''${XDG_RUNTIME_DIR:-/tmp}/low-battery-notify"
      NOTIFY_GAP=300

      # 没有电池设备（台式机）直接退出
      if [[ ! -f "$CAPACITY_FILE" ]] || [[ ! -f "$STATUS_FILE" ]]; then
        exit 0
      fi

      CAPACITY=$(cat "$CAPACITY_FILE")
      STATUS=$(cat "$STATUS_FILE")

      # 不在放电中或电量高于阈值，重置标记后退出
      if [[ "$STATUS" != "Discharging" ]] || [[ "$CAPACITY" -gt "$THRESHOLD" ]]; then
        rm -f "$MARKER_DIR/last_notify" "$MARKER_DIR/last_capacity"
        exit 0
      fi

      mkdir -p "$MARKER_DIR"
      NOW=$(date +%s)

      LAST_NOTIFY=0
      if [[ -f "$MARKER_DIR/last_notify" ]]; then
        LAST_NOTIFY=$(cat "$MARKER_DIR/last_notify")
      fi

      LAST_CAP=100
      if [[ -f "$MARKER_DIR/last_capacity" ]]; then
        LAST_CAP=$(cat "$MARKER_DIR/last_capacity")
      fi

      # 距上次通知不到5分钟且电量没再降，跳过
      if [[ $((NOW - LAST_NOTIFY)) -lt "$NOTIFY_GAP" ]] && [[ "$CAPACITY" -ge "$LAST_CAP" ]]; then
        exit 0
      fi

      notify-send -u critical \
        "🔋 电量过低" \
        "当前电量 ''${CAPACITY}%，请尽快连接电源！" \
        -i battery-caution \
        -t 10000

      echo "$NOW" > "$MARKER_DIR/last_notify"
      echo "$CAPACITY" > "$MARKER_DIR/last_capacity"
    '';
  };
in
{

  home.stateVersion = "25.11";

  home.packages = [
    pkgs.${namespace}."pv-inspect"
    pkgs.aliyun-cli
    pkgs.openbao
    inputs.clan-core.packages.${pkgs.system}.clan-cli
    # sops/clan 手工 rekey、PQ key 备份校验用（提供 age 与 age-keygen）
    pkgs.age
  ];

  programs.k9s = {
    enable = true;
    plugins = {
      pv_inspect = {
        shortCut = "p";
        description = "Inspect PVC with pv_inspect";
        scopes = [ "pvc" ];
        command = "pv_inspect";
        background = false;
        args = [
          "-n"
          "$NAMESPACE"
          "$NAME"
        ];
      };
    };
  };

  internal.javalib.enable = true;

  snowfallorg.user.enable = true;

  # 低电量通知：每分钟检查一次，电量 ≤15% 且未插电时弹窗提醒
  systemd.user.services.low-battery-notify = {
    Unit.Description = "Send notification when battery level is low";
    Service = {
      Type = "oneshot";
      ExecStart = "${lowBatteryScript}/bin/low-battery-notify";
    };
  };

  systemd.user.timers.low-battery-notify = {
    Unit.Description = "Check battery level periodically";
    Timer = {
      OnBootSec = "1min";
      OnUnitActiveSec = "1min";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  internal = {

    ccr-router.enable = false;

    #desktop.kde.enable = true;
    desktop.niri.enable = true;
    gpui-shell.enable = false;
    wayle.enable = false;
    noctalia.enable = true;
    emacs = {
      enable = true;
      type = "doom";
    };
    neomacs.enable = true;
    # 编辑器 daemon/client 选择：gnu = GNU Emacs 的 services.emacs；
    # neomacs = Neomacs daemon（需 neomacs.enable = true）。
    # 改这一行 rebuild，Mod+X / $EDITOR / emacsclient.desktop 会一起切换。
    editor.runtime = "neomacs";
    terminal = "ghostty";
    ghostty.enable = true;
    gpg.enable = true;
    password-store.enable = true;
    shell = {
      enable = "bash";
      #provider = "MiniMax";
      provider = "GLM";
    };

    cc-proxy.enable = false;
    sops.enable = true;

    bash.enable = true;

    #fish.provider = "MiniMax";
    #fish.provider = "GLM";
    #fish.provider = "Qwen";

    modules = {
      codex.enable = true;
      # 共享 skill 声明：一份清单同时投放到 ~/.agents/skills（pi/DSH/Codex）
      # 与 ~/.claude/skills（Claude Code），源见 modules/home/skills。
      skills.enable = true;
      fcitx5.enable = true;
      rime.enable = true;
      fuzzel.enable = true;
      packages = {
        enable = true;
      };
      # virt-manager dconf 连接配置（桌面机用）；nova13 无桌面显式关闭。
      devconf.enable = true;
      dsh = {
        enable = true;
        # 密钥走 sops.templates 生成 env 文件（激活时解密），dsh-web 服务用 EnvironmentFile 读入。
        # 不能用 Environment=placeholder：那是求值期占位符，写入单元后不会被解密。
        envFile = config.sops.templates."dsh.env".path;
        # 面板从别的机器用 .local 名访问时，Host/Origin fence 需要这个 authority
        # 才放行（默认只信 loopback 的 Host；实测 Host: dsh-zen14.local → 401）。
        # 值写在这里而不是手工改 systemd 单元：单元由 activation 重新生成，手改会被覆盖。
        web.trustedHosts = [ "dsh-zen14.local" ];
        # 本地 TUI（ccch1mneyyy/dsh-TUI）**关闭**：npm 发布的 tarball 里没有任何
        # 运行期依赖（emoji-regex / react / chalk … 全在 dependencies 但不在包里），
        # 而在 nix 侧补齐依赖要跑一次固定输出的 `npm install`（沙箱里无 lockfile，
        # 实测十几分钟不收尾）。改用它自己的远程客户端：
        #   dsh-tui-remote —— 只画界面、把 RPC 转发给常驻的 dsh-web
        # 该客户端不依赖这个开关（见 modules/home/dsh 的 home.packages 注释）。
        plugins.tui.enable = false;
        # ACP 服务端（Emacs agent-shell / Zed 等）：代码在 modules/home/dsh 与
        # pkgs/dsh-local 里备着，但**默认不开** —— 开启会给 dsh 组合加两个 bundle，
        # 进而要求重新装配 dsh 安装树（rebound 后的 base/headless/web-app 本地无
        # 缓存，要么重新拉、要么从源码构一次，约 40 分钟）。Emacs 侧改用
        # dsh-emacs：dsh web 的 HTTP 客户端，连已在跑的服务，零 nix 改动。
        plugins.acp.enable = false;
        # dsh-superagent（面向单个 GitHub 仓库的主动式 agent，上游研究原型）：
        # 独立 profile `nix-superagent` + systemd 单元 dsh-superagent + 面板
        # http://127.0.0.1:3082。先只接「跑起来、面板能开」这一段：GitHub agent
        # 账号（~/.config/gh-agent）与仓库/Sources/Policy 都在面板里配，配好之前
        # 它停在 setup 等待状态，不轮询任何东西。
        plugins.superagent.enable = true;
      };
      pi = {
        enable = true;
        superpowers.enable = false;
      };
      prettier = {
        enable = true;
        nginxPlugin = true;
      };
      tmux.enable = true;
      # agent-shell：用 bubblewrap 把凭据目录挂成空 tmpfs 后启动 agent。
      # agent 在里面照样能干活，但读不到 ~/.aliyun、~/.kube、~/.ssh、pass 等；
      # 且 bwrap 的 no_new_privs 让 sudo 直接失效（实测报 "no new privileges"）。
      agent-shell.enable = true;
      # eca.enable = true;
    };

    vcs = {
      user = {
        name = "zrubing";
        email = "rubingem@gmail.com";
      };
    };
  };

}
