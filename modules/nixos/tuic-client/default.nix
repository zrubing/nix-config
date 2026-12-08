{
  config,
  inputs,
  lib,
  namespace,
  pkgs,
  ...
}:
let
  cfg = config.${namespace}.tuic-client;
  mysecrets = inputs.mysecrets;

  # 每个实例 = 一个上游节点 + 一个本地 SOCKS5 端口。
  # uuid / password 全机共用（同一套服务端凭据），只有 server 地址和端口不同，
  # 所以 server 一份密文，uuid/password 只声明一次。
  instanceModule = {
    options = {
      serverSecret = lib.mkOption {
        type = lib.types.str;
        description = ''
          mysecrets 下存放 "host:port" 单行的 age 密文名（不含 .age）。
          SNI 由客户端从 host 推导。
        '';
      };

      ipSecret = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          mysecrets 下存放单个 IP 字面量的 age 密文名（不含 .age）。
          用于把同一台上游固定到某一地址族：server 仍写主机名（SNI 从它
          推导），ip 覆盖实际连接的地址，避免在公开仓库里写 v6 字面量。
        '';
      };

      sni = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          TLS SNI。server 是 IP 字面量时必须显式给出，否则客户端拿 IP 当
          主机名校验证书，必然失败。留空表示从 server 的 host 推导。
        '';
      };

      listen = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1:12190";
        description = "本地 SOCKS5 监听地址（TCP + UDP ASSOCIATE 同一端口）。";
      };
    };
  };

  # 配置在启动时渲染：age 密文里的 server/uuid/password 只以文件形式出现，
  # 明文配置只落在 tmpfs（/run）上，权限 0400、属主是服务用户。
  renderConfig =
    name: inst:
    pkgs.writeShellScript "tuic-client-${name}-render-config" ''
      set -euo pipefail

      install -d -m 0750 -o ${cfg.user} -g ${cfg.group} /run/tuic-client-${name}

      umask 077
      {
        printf 'server = "%s"\n' "$(tr -d '\n' < ${config.age.secrets.${inst.serverSecret}.path})"
        ${lib.optionalString (inst.ipSecret != null) ''
          printf 'ip = "%s"\n' "$(tr -d '\n' < ${config.age.secrets.${inst.ipSecret}.path})"
        ''}
        printf 'uuid = "%s"\n' "$(tr -d '\n' < ${config.age.secrets."relay/tuic-uuid".path})"
        printf 'password = "%s"\n' "$(tr -d '\n' < ${config.age.secrets."relay/tuic-password".path})"
        printf 'log_level = "%s"\n' ${lib.escapeShellArg cfg.logLevel}
        printf 'udp_relay_mode = "native"\n'
        printf 'reconnect = true\n'
        # lazy 是上游默认值，对服务化部署是错的，见下面 healthcheckScript 的注释。
        # eager 在启动时握手，失败就以非零码退出，systemd 会重试。
        printf 'lazy = false\n'
        ${lib.optionalString (inst.sni != null || cfg.skipCertVerify) ''
          printf '\n[tls]\n'
        ''}
        ${lib.optionalString (inst.sni != null) ''
          printf 'sni = "%s"\n' ${lib.escapeShellArg inst.sni}
        ''}
        ${lib.optionalString cfg.skipCertVerify ''
          printf 'skip_cert_verify = true\n'
        ''}
        printf '\n[local]\n'
        printf 'server = "%s"\n' ${lib.escapeShellArg inst.listen}
      } > /run/tuic-client-${name}/config-with-secret.toml.tmp

      chown ${cfg.user}:${cfg.group} /run/tuic-client-${name}/config-with-secret.toml.tmp
      chmod 0400 /run/tuic-client-${name}/config-with-secret.toml.tmp
      mv /run/tuic-client-${name}/config-with-secret.toml.tmp /run/tuic-client-${name}/config-with-secret.toml
    '';
  # 实例由节点 meta 派生：节点退役 = meta 里删掉一条（或 enabled: false），
  # 两台主机的 unit 一起消失，不需要再改两份 nix 文件（原先 zen14/nova13 各抄一份）。
  # listen 取节点的 socks port —— 与 sib 出站指向的 127.0.0.1:<port> 是同一个值，
  # 端口只声明一次。
  metaNodes =
    if cfg.nodesFile == null then
      [ ]
    else
      lib.filter (
        n: (n.enabled or true) && (n.kind or "") == "socks" && (n.relay or null) != null
      ) ((builtins.fromJSON (builtins.readFile cfg.nodesFile)).nodes or [ ]);

  derivedInstances = lib.listToAttrs (
    map (
      n:
      lib.nameValuePair n.relay.instance {
        serverSecret = n.relay.serverSecret;
        ipSecret = n.relay.ipSecret or null;
        sni = n.relay.sni or null;
        listen = "127.0.0.1:${toString n.port}";
      }
    ) metaNodes
  );

  instances = derivedInstances // cfg.instances;

  # 存活看护：客户端进程活着不等于能用。
  #
  # 真正的病因是 lazy 模式（默认值）：它把上游连接推迟到「第一个 socks 请求」，
  # 而那次初始化一旦失败就被记成**永久**失败，此后每个请求都立刻返回同一条缓存
  # 下来的错误，永不重试。`reconnect = true` 管不着它 —— 重连守护只在连接建立过
  # 一次之后才存在。2026-12-08 开机 16 秒时第一个请求撞上还没就绪的网络，实例就
  # 这样静止了 3 小时 46 分：2595 条同样的错、每次 25ms、systemd 全程认为健康。
  # 日志里只有一行 `socks_in_handler: Callback` —— 上层把真实原因（eyre 的
  # source）丢掉了，所以它连「为什么失败」都不会说。
  #
  # 主修是配置里的 `lazy = false`：启动即握手，失败就退出，让 systemd 重试。
  # 这里的看护是二道保险 —— 它不看进程状态，看「经它出去能不能拿到东西」，
  # 能兜住将来任何别的「进程活着但链路死了」的形态。连续 N 次失败才重启，并且
  # 给重启加冷却：上游真挂了的时候重启是无效的，别每轮都掐一次会话。
  healthcheckScript = pkgs.writeShellScript "tuic-client-healthcheck" ''
    set -uo pipefail
    state_dir=/var/lib/tuic-client-health
    mkdir -p "$state_dir"
    rc=0

    probe() {
      ${pkgs.curl}/bin/curl -fsS -o /dev/null --max-time 8 \
        -x "socks5h://$1" ${lib.escapeShellArg cfg.healthcheck.probeUrl}
    }

    check() {
      local name="$1" listen="$2" dir="" fails=0 now=0 last=0
      dir="$state_dir/$name"
      mkdir -p "$dir"

      if probe "$listen"; then
        echo 0 > "$dir/fails"
        return 0
      fi

      fails=$(( $(cat "$dir/fails" 2>/dev/null || echo 0) + 1 ))
      echo "$fails" > "$dir/fails"
      if [ "$fails" -lt ${toString cfg.healthcheck.failures} ]; then
        echo "$name（$listen）探测失败 $fails/${toString cfg.healthcheck.failures}" >&2
        return 0
      fi

      now=$(date +%s)
      last=$(cat "$dir/last-restart" 2>/dev/null || echo 0)
      if [ $(( now - last )) -lt ${toString cfg.healthcheck.cooldown} ]; then
        echo "$name（$listen）仍失败，但 $(( (now - last) / 60 )) 分钟前刚重启过，跳过" >&2
        return 0
      fi

      echo "$name（$listen）连续 $fails 次探测失败，重启 tuic-client-$name.service" >&2
      ${config.systemd.package}/bin/systemctl restart "tuic-client-$name.service" || rc=1
      echo 0 > "$dir/fails"
      echo "$now" > "$dir/last-restart"
    }

    ${lib.concatStrings (
      lib.mapAttrsToList (
        n: i: "check ${lib.escapeShellArg n} ${lib.escapeShellArg i.listen}\n"
      ) instances
    )}
    exit "$rc"
  '';
in
{
  options.${namespace}.tuic-client = with lib; {
    enable = mkEnableOption "TUIC v2 client exposing local SOCKS5 inbounds";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../../packages/tuic-client-bin { };
      defaultText = lib.literalExpression "pkgs.callPackage ../../../packages/tuic-client-bin { }";
      description = "tuic-client package to run.";
    };

    nodesFile = mkOption {
      type = types.nullOr types.path;
      default = "${mysecrets}/proxy-nodes.meta.json";
      defaultText = lib.literalExpression ''"''${inputs.mysecrets}/proxy-nodes.meta.json"'';
      description = ''
        节点清单的明文 meta（nix-secrets 里那份）。本模块从它派生实例：
        kind=socks 且带 relay 的节点，一个节点一个实例，listen 取节点 port。
        设成 null 表示完全由 instances 手写（不推荐：节点退役时会漏删 unit）。
      '';
    };

    logLevel = mkOption {
      type = types.str;
      # info 会把每个 UDP 包都写一行：实测 2 分钟 2670 行，一天上百 MB。
      # 排障时临时设成 info，平时 warn。
      default = "warn";
      description = "tuic-client 日志级别。";
    };

    skipCertVerify = mkOption {
      type = types.bool;
      default = false;
      description = "跳过证书校验。仅用于排查证书链问题，正常情况不要打开。";
    };

    user = mkOption {
      type = types.str;
      default = "tuic-client";
      description = "运行服务的系统用户。";
    };

    group = mkOption {
      type = types.str;
      default = "tuic-client";
      description = "运行服务的系统组。";
    };

    instances = mkOption {
      type = types.attrsOf (types.submodule instanceModule);
      default = { };
      description = "TUIC 上游实例，键名进 unit 名（tuic-client-<name>）。";
    };

    healthcheck = {
      enable = mkOption {
        type = types.bool;
        default = true;
    description = ''
          存活看护：定期经每个实例的本地端口打一发 204，连续失败就重启该实例。

          进程活着不代表能用 —— 这是主修（`lazy = false`）之外的第二道保险，
          覆盖任何「链路已死但进程没退出」的形态。
        '';
      };

      interval = mkOption {
        type = types.str;
        default = "2min";
        description = "看护间隔。";
      };

      failures = mkOption {
        type = types.ints.positive;
        default = 3;
        description = "连续失败多少次才重启。按默认间隔算，一个卡死的实例最多 6 分钟被发现。";
      };

      cooldown = mkOption {
        type = types.ints.positive;
        default = 900;
        description = ''
          两次重启之间的最短间隔（秒）。上游真的挂掉时重启是无效的，冷却避免
          每轮都掐一次会话、把 journal 刷满。探测本身仍然每轮都跑，恢复后计数
          立刻清零。
        '';
      };

      probeUrl = mkOption {
        type = types.str;
        default = "https://www.gstatic.com/generate_204";
        description = "看护探测用的 URL，走每个实例自己的 socks 端口。";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    age.secrets =
      {
        "relay/tuic-uuid".file = "${mysecrets}/relay/tuic-uuid.age";
        "relay/tuic-password".file = "${mysecrets}/relay/tuic-password.age";
      }
      # 服务端地址不写进公开仓库的 nix 文件，和 uuid/password 一样走密文。
      // lib.mapAttrs' (
        _: inst: lib.nameValuePair inst.serverSecret { file = "${mysecrets}/${inst.serverSecret}.age"; }
      ) instances
      // lib.foldl' (
        acc: inst:
        acc
        // lib.optionalAttrs (inst.ipSecret != null) {
          ${inst.ipSecret} = {
            file = "${mysecrets}/${inst.ipSecret}.age";
          };
        }
      ) { } (lib.attrValues instances);

    users.groups.${cfg.group} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
    };

    systemd.services = lib.mapAttrs' (
      name: inst:
      lib.nameValuePair "tuic-client-${name}" {
        description = "TUIC v2 client (SOCKS5 ${inst.listen})";
        after = [
          "network-online.target"
          "run-agenix.d.mount"
        ];
        wants = [ "network-online.target" ];
        # agenix 在本仓库是 activation script 安装的（/run/agenix 指向
        # /run/agenix.d/<generation>），没有 agenix.service 这个单元。
        requires = [ "run-agenix.d.mount" ];
        wantedBy = [ "multi-user.target" ];
        # 上游暂时不可达时本服务会「起不来 → 退出 → 重试」，这是设计行为。
        # 让 systemd 永不放弃：默认的启动频率限制（10 秒内 5 次）会把这条链路
        # 直接判死，等于又回到「没人收拾」的状态。退避由下面的 RestartSteps 做。
        startLimitIntervalSec = 0;
        # 密文内容变了就重启（agenix 路径稳定，unit 文本不变，不写这条不会动）。
        restartTriggers = [
          (builtins.hashFile "sha256" "${mysecrets}/${inst.serverSecret}.age")
          (builtins.hashFile "sha256" "${mysecrets}/relay/tuic-uuid.age")
          (builtins.hashFile "sha256" "${mysecrets}/relay/tuic-password.age")
        ]
        ++ lib.optional (inst.ipSecret != null) (builtins.hashFile "sha256" "${mysecrets}/${inst.ipSecret}.age");

        serviceConfig = {
          Type = "simple";
          User = cfg.user;
          Group = cfg.group;
          # `+` 前缀 = 以 root 跑（ExecStartPre 默认继承 User=），
          # 只有它需要读 /run/agenix 下 root:0400 的密文。
          ExecStartPre = "+${renderConfig name inst}";
          ExecStart = "${cfg.package}/bin/tuic-client --config /run/tuic-client-${name}/config-with-secret.toml";
          Restart = "always";
          RestartSec = 5;
          # 逐次退避 5→10→20→40，封顶 60 秒：上游真挂了的时候不必每 5 秒敲一次。
          RestartSteps = 4;
          RestartMaxDelaySec = 60;

          RuntimeDirectory = "tuic-client-${name}";
          RuntimeDirectoryMode = "0750";

          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          RestrictNamespaces = true;
          LockPersonality = true;
        };
      }
    ) instances
    # mihomo 把 tuic 节点当成 127.0.0.1 上的 socks5 上游，先起客户端再起 mihomo。
    // lib.optionalAttrs config.${namespace}.miho.enable {
      mihomo = {
        after = lib.mapAttrsToList (name: _: "tuic-client-${name}.service") instances;
        wants = lib.mapAttrsToList (name: _: "tuic-client-${name}.service") instances;
      };
    }
    // lib.optionalAttrs cfg.healthcheck.enable {
      tuic-client-healthcheck = {
        description = "经每个实例的 socks 端口探一次活，卡死就重启";
        after = lib.mapAttrsToList (name: _: "tuic-client-${name}.service") instances;
        path = [
          pkgs.curl
          pkgs.coreutils
        ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${healthcheckScript}";
          StateDirectory = "tuic-client-health";
          StateDirectoryMode = "0700";
        };
      };
    };

    systemd.timers.tuic-client-healthcheck = lib.mkIf cfg.healthcheck.enable {
      description = "定时探活各实例的 socks 端口";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitActiveSec = cfg.healthcheck.interval;
        AccuracySec = "30s";
        Unit = "tuic-client-healthcheck.service";
      };
    };
  };
}
