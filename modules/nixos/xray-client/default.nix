{
  config,
  inputs,
  lib,
  namespace,
  pkgs,
  ...
}:
let
  cfg = config.${namespace}.xray-client;
  mysecrets = inputs.mysecrets;
  secretPath = config.age.secrets."xray-client-conf.json".path;
  uuidSecretPath = config.age.secrets."relay/xray-uuid".path;
  generatedConfigPath = "/run/xray-client/config.json";
  # 临时文件必须以 .json 结尾：xray 按扩展名判断配置格式，
  # config.json.tmp 会被拒（core: Failed to get format），退出码 23。
  generatedConfigTmpPath = "/run/xray-client/config.next.json";
  upstreamXray = pkgs.callPackage ../../../packages/xray-core-bin { };
  markNumber = 102; # 0x66, intentionally outside mihomo's 0x200/0xf00 mark mask
  ensureRoutingScript = pkgs.writeShellScript "xray-client-ensure-routing" ''
    set -euo pipefail

    while ${pkgs.iproute2}/bin/ip rule del priority ${toString cfg.mihomoBypass.policyRulePriority} fwmark ${toString cfg.mihomoBypass.mark} lookup main 2>/dev/null; do :; done
    ${pkgs.iproute2}/bin/ip rule add priority ${toString cfg.mihomoBypass.policyRulePriority} fwmark ${toString cfg.mihomoBypass.mark} lookup main

    while ${pkgs.iproute2}/bin/ip -6 rule del priority ${toString cfg.mihomoBypass.policyRulePriority} fwmark ${toString cfg.mihomoBypass.mark} lookup main 2>/dev/null; do :; done
    ${pkgs.iproute2}/bin/ip -6 rule add priority ${toString cfg.mihomoBypass.policyRulePriority} fwmark ${toString cfg.mihomoBypass.mark} lookup main
  '';
  cleanupRoutingScript = pkgs.writeShellScript "xray-client-cleanup-routing" ''
    set -euo pipefail

    while ${pkgs.iproute2}/bin/ip rule del priority ${toString cfg.mihomoBypass.policyRulePriority} fwmark ${toString cfg.mihomoBypass.mark} lookup main 2>/dev/null; do :; done
    while ${pkgs.iproute2}/bin/ip -6 rule del priority ${toString cfg.mihomoBypass.policyRulePriority} fwmark ${toString cfg.mihomoBypass.mark} lookup main 2>/dev/null; do :; done
  '';
  # prepare 脚本用到的外部命令。两个调用方（服务启动 / 定时刷新）必须共用同一份，
  # 少一个包的表现是「脚本在某个调用路径上找不到命令」，只在其中一边复现。
  preparePath = [
    pkgs.jq
    pkgs.coreutils
    pkgs.gnused
    pkgs.gnugrep
    pkgs.gawk
    pkgs.util-linux
    # prepare 脚本用 getent 解析 v6 冗余腿的 AAAA。
    # glibc.bin 从 2.42 起不再带 getent，它是独立包。
    pkgs.getent
  ];
  prepareConfigScript = pkgs.writeShellScript "xray-client-prepare-config" ''
    set -euo pipefail

    install -d -m 0750 -o xray-client -g xray-client /run/xray-client

    # 服务启动与定时刷新都会跑本脚本；两个写者同时改同一个 config.next.json
    # 会互相截断。锁跟着这个文件走，不跟着进程走。
    exec 9>/run/xray-client/prepare.lock
    flock -w 120 9

    # agenix 在 activation 阶段解密，服务启动时文件可能还没落盘，等一会儿。
    i=0
    while [ ! -s ${uuidSecretPath} ]; do
      i=$((i + 1))
      if [ "$i" -ge 60 ]; then
        echo "${uuidSecretPath} 在 60s 内没有出现" >&2
        exit 1
      fi
      sleep 1
    done

    # v6 冗余腿的地址：显式配置优先，留空就从 proxy 出站的域名现解析 AAAA。
    # 写死 anycast 地址会在对方换段时静默失效，而这个值本来就能从 DNS 拿到。
    #
    # 2026-12-09 修：这里原本是「解析一次，解析不到就静默把这条腿删掉」，而
    # prepare 只在服务启动时跑一次 —— nova13 因此在 11-22 那次启动时永久丢了
    # 这条腿（对应的节点连续 811 轮探测失败，17 天无人发现）。三处修正：
    #   · 有界重试：早启动时 DNS 常常还没就绪，解析失败不代表域名没有 AAAA；
    #   · 区分「没有 AAAA」与「解析失败」：glibc 的 ahostsv6 对 v4-only 的域名
    #     会回 ::ffff:a.b.c.d。那不是 v6 地址，照收会得到一条看着是 v6、实际
    #     走 v4 的假腿，上层 url-test 也就挑不出任何东西；
    #   · 地址要钉住：解析失败时沿用上一次渲染的地址，一条活着的腿不该被一次
    #     DNS 抖动删掉。
    #
    # 为什么不能「每次都取解析结果的第一条」：这个域名有多条 AAAA，getent 只
    # 返回其中一条而顺序会变（实测两条记录交替成为第一条）。直接取第一条 =
    # 地址在两条之间来回漂，定时刷新会以「渲染结果变了」为由反复重启
    # xray-client，把 1086/1087/1088 上的连接统统掐断。正确做法是反过来：旧地址
    # 只要还在应答集合里就沿用它，只有它真的从应答里消失才换。
    v6addr=${lib.escapeShellArg cfg.v6Fallback.address}
    v6flag=${if cfg.v6Fallback.enable then "true" else "false"}
    v6_wait=${toString cfg.v6Fallback.resolveTimeout}
    if [ "$v6flag" = true ] && [ -z "$v6addr" ]; then
      v6domain="$(${pkgs.jq}/bin/jq -r '.outbounds[] | select(.tag == "proxy") | .settings.vnext[0].address // empty' ${secretPath} | head -n1)"
      # 上一次渲染用的地址。
      prev_v6addr="$(${pkgs.jq}/bin/jq -r '
        if ([.inbounds[]? | select(.tag == "socks-v6")] | length) > 0
        then (.outbounds[]? | select(.tag == "proxy-v6") | .settings.vnext[0].address // empty)
        else empty end' ${generatedConfigPath} 2>/dev/null || true)"
      case "$v6domain" in
        *:*) v6addr="$v6domain" ;;
        "")
          echo "v6 冗余腿：配置里没有 proxy 出站，推不出地址" >&2
          ;;
        *)
          raw=""
          all_v6=""
          deadline=$(( $(date +%s) + v6_wait ))
          while :; do
            # 有应答就停：无应答才是「解析失败」，值得重试。
            raw="$(getent ahostsv6 "$v6domain" 2>/dev/null || true)"
            if [ -n "$raw" ]; then
              # v4-mapped（::ffff:a.b.c.d）不是 v6 地址，收下会得到一条看着是
              # v6、实际走 v4 的假腿，上层按族挑节点就全错了。
              all_v6="$(printf '%s\n' "$raw" | awk '$1 !~ /^::ffff:/ {print $1}' | sort -u)"
              break
            fi
            [ "$(date +%s)" -lt "$deadline" ] || break
            sleep 2
          done

          if [ -n "$all_v6" ] && [ -n "$prev_v6addr" ]; then
            while IFS= read -r a; do
              if [ "$a" = "$prev_v6addr" ]; then v6addr="$prev_v6addr"; fi
            done <<< "$all_v6"
          fi
          if [ -z "$v6addr" ] && [ -n "$all_v6" ]; then
            v6addr="$(printf '%s\n' "$all_v6" | head -n1)"
            if [ -n "$prev_v6addr" ]; then
              echo "v6 冗余腿：旧地址 $prev_v6addr 已不在应答里，改用 $v6addr" >&2
            fi
          fi
          if [ -n "$raw" ] && [ -z "$all_v6" ]; then
            echo "v6 冗余腿：$v6domain 只有 v4-mapped 结果，没有 AAAA" >&2
          fi
          ;;
      esac

      if [ -z "$v6addr" ]; then
        if [ -n "$prev_v6addr" ]; then
          v6addr="$prev_v6addr"
          echo "v6 冗余腿：这次没解析到 AAAA，沿用上一次渲染的地址" >&2
        else
          v6flag=false
          echo "v6 冗余腿：''${v6_wait}s 内没解析到 $v6domain 的 AAAA，也没有历史地址，本次不生成" >&2
        fi
      fi
    fi

    ${pkgs.jq}/bin/jq \
      --argjson mark ${toString cfg.mihomoBypass.mark} \
      --argjson v6 "$v6flag" \
      --arg v6addr "$v6addr" \
      --argjson v6port ${toString cfg.v6Fallback.port} '
      def markStream:
        .sockopt = ((.sockopt // {}) + { mark: $mark });

      # xhttp 的下载腿可以在 xhttpSettings.downloadSettings（直接字段）或
      # xhttpSettings.extra.downloadSettings（Xray 会把 extra 展开并覆盖
      # xhttpSettings 的其余字段）里；两处都必须带 mark，否则下载连接没有
      # fwmark 0x66，会落进 mihomo TUN 的 table 2022 而不是 main。
      def withSockopt:
        .streamSettings = (.streamSettings // {})
        | .streamSettings |= markStream
        | if .streamSettings.xhttpSettings? then
            .streamSettings.xhttpSettings |= (
              (if .downloadSettings? then .downloadSettings |= markStream else . end)
              | (if .extra?.downloadSettings? then .extra.downloadSettings |= markStream else . end)
            )
          else
            .
          end;

      .outbounds = ((.outbounds // []) | map(
        if (.protocol == "freedom" or .protocol == "blackhole") then
          .
        else
          withSockopt
        end
      ))

      # v6 冗余腿：把 proxy 复制一份，只把地址换成 IPv6 字面量。
      # 域名写法的出站虽然自带 v4→v6 的连接回退（实测黑洞 v4 后仍能通），
      # 但回退发生在连接失败时；v4 只是拥塞/被限速时不会切。这里给出独立的
      # v6 出站，让 mihomo 侧的 url-test 按延迟决定走哪族。
      | if $v6 then
          .inbounds = ((.inbounds // []) + [
            { tag: "socks-v6", listen: "127.0.0.1", port: $v6port,
              protocol: "socks", settings: { auth: "noauth", udp: true } }
          ])
          # v6 冗余腿只换主出站地址不够：如果保留 xhttp 的上下行分离，
          # downloadSettings 仍指向原地址（可能是 v4 直连或双栈域名），这条腿
          # 的下行仍会走 v4。v6 腿按单连接渲染（去掉两处 downloadSettings），
          # 让上下行都经主出站地址的 IPv6 字面量。
          | .outbounds = ((.outbounds // []) + [
              (.outbounds[] | select(.tag == "proxy")
                | .tag = "proxy-v6"
                | .settings.vnext[0].address = $v6addr
                | if .streamSettings.xhttpSettings? then
                    .streamSettings.xhttpSettings |= (
                      (if has("downloadSettings") then del(.downloadSettings) else . end)
                      | (if (.extra? // {}) | has("downloadSettings")
                         then .extra |= del(.downloadSettings)
                         else . end)
                    )
                  else
                    .
                  end)
            ])
          | .routing.rules = ([
              { type: "field", inboundTag: ["socks-v6"], outboundTag: "proxy-v6" }
            ] + ((.routing // {}).rules // []))
        else
          .
        end
    ' ${secretPath} > ${generatedConfigTmpPath}

    # jq 对空输入是「退出码 0 + 零字节输出」，不拦的话后面 xray -test 只会给一个
    # 无信息的 status=23。先把「密文没落盘/为空」这种真实故障点报出来。
    if [ ! -s ${generatedConfigTmpPath} ]; then
      echo "生成的 xray 配置为空：${secretPath} 可能是空文件或未被 agenix 解密" >&2
      ls -l ${secretPath} >&2 || true
      exit 1
    fi

    # UUID 只存在于 relay/xray-uuid.age，配置密文里是 __XRAY_UUID__ 占位符。
    # uuid 只含 [0-9a-f-]，sed 替换串里没有需要转义的字符。
    uuid="$(tr -d '\n' < ${uuidSecretPath})"
    sed -i "s|__XRAY_UUID__|$uuid|g" ${generatedConfigTmpPath}

    if grep -q "__XRAY_" ${generatedConfigTmpPath}; then
      echo "xray 配置里仍有未替换的占位符" >&2
      exit 1
    fi

    # 配置错误就在激活阶段炸掉，别让服务起在错误状态上。
    # 注意：xray 把包括报错在内的所有输出都写到 stdout，不能重定向掉，
    # 否则 journal 里只剩一个没有信息量的 status=23。
    if ! ${cfg.package}/bin/xray run -test -c ${generatedConfigTmpPath}; then
      echo "xray 配置自检失败，原因见上面 xray 的输出" >&2
      exit 1
    fi

    chown xray-client:xray-client ${generatedConfigTmpPath}
    chmod 0400 ${generatedConfigTmpPath}
    mv ${generatedConfigTmpPath} ${generatedConfigPath}
  '';

  # v6 冗余腿的地址来自 DNS，而 DNS 在开机那一刻不一定就绪、地址也会随 CDN
  # 换段。prepare 只在服务启动时跑一次，于是「启动时没解析到」= 这条腿永久
  # 消失（2026-11-22 → 12-09 实测 17 天无人发现）。这里每 15 分钟重算一次，
  # 且只有渲染结果真的变了才重启 —— 重启会掐断正在走的连接。
  refreshV6Script = pkgs.writeShellScript "xray-client-v6-refresh" ''
    set -euo pipefail

    before="$(sha256sum ${generatedConfigPath} 2>/dev/null | cut -d' ' -f1 || true)"
    ${prepareConfigScript}
    after="$(sha256sum ${generatedConfigPath} 2>/dev/null | cut -d' ' -f1 || true)"

    if [ -n "$before" ] && [ "$before" != "$after" ]; then
      echo "v6 冗余腿：渲染结果变了（''${before:0:12} → ''${after:0:12}），重启 xray-client" >&2
      ${config.systemd.package}/bin/systemctl restart xray-client.service
    else
      echo "v6 冗余腿：渲染结果未变（''${after:0:12}），不重启" >&2
    fi
  '';
in
{
  options.${namespace}.xray-client = with lib; {
    enable = mkEnableOption "xray client socks proxy";

    package = mkOption {
      type = types.package;
      default = upstreamXray;
      defaultText = lib.literalExpression "pkgs.callPackage ../../../packages/xray-core-bin { }";
      description = "xray package to run.";
    };

    configSecretFile = mkOption {
      type = types.str;
      default = "xray-client-conf.json.age";
      description = "age-encrypted xray client config file under inputs.mysecrets.";
    };

    uuidSecretFile = mkOption {
      type = types.str;
      default = "relay/xray-uuid.age";
      description = ''
        age-encrypted file under inputs.mysecrets holding the upstream VLESS UUID。
        配置密文里对应的位置写 `__XRAY_UUID__`，由 prepare 服务在启动时注入，
        轮换 UUID 只需替换本文件。
      '';
    };

    userId = mkOption {
      type = types.nullOr types.int;
      default = null;
      example = 983;
      description = ''
        Static uid/gid for the xray-client service user; also used by nftables skuid matching.
        Required when mihomoBypass is enabled, because nftables rules are checked at build time
        and cannot resolve dynamically allocated NixOS users in the build sandbox.
      '';
    };

    mihomoBypass = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Mark xray-client outbound packets and route them through the main table,
          so mihomo TUN will not capture xray's own upstream connections.
        '';
      };

      mark = mkOption {
        type = types.int;
        default = markNumber;
        description = "Firewall mark used for xray-client outbound packets.";
      };

      injectXraySockopt = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Generate a runtime xray config from the encrypted one: inject
          streamSettings.sockopt.mark into proxy outbounds, and substitute the
          __XRAY_UUID__ placeholder with the value from uuidSecretFile.

          不能关闭：配置密文里的 UUID 已经是占位符，关掉后 xray 会拿字面量启动。
        '';
      };

      policyRulePriority = mkOption {
        type = types.int;
        default = 50;
        description = "Priority for fwmark policy routing rules used by xray-client.";
      };

    };

    v6Fallback = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          额外派生一个只走 IPv6 的 socks 入站（默认 127.0.0.1:1088），出站固定连
          address 的 IPv6 字面量。用途是同一条 CDN 路径的 v4/v6 冗余：v4 只是
          拥塞或限速时，域名出站不会切族，必须有一条独立的 v6 出站才能让上层
          url-test 挑到。
        '';
      };

      address = mkOption {
        type = types.str;
        default = "";
        description = ''
          留空表示启动时从 proxy 出站的域名解析 AAAA；只有想固定到某个地址
          （例如临时绕开 DNS）时才填。Cloudflare 的 anycast 段会变，写死会让
          这条腿在某天静默失效。
        '';
      };

      port = mkOption {
        type = types.port;
        default = 1088;
        description = ''
          v6 冗余入站的本地监听端口，必须与 nix-secrets 的
          proxy-nodes.meta.json 里那条 socks 节点的 port 一致。
        '';
      };

      resolveTimeout = mkOption {
        type = types.ints.positive;
        default = 60;
        description = ''
          AAAA 解析的重试窗口（秒）。启动早期 DNS 可能还没就绪，解析失败一次
          就把这条腿删掉是不可接受的。窗口过后仍解析不到时，沿用上一次渲染
          出来的地址；连历史地址都没有才真的不生成这条腿。
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.mihomoBypass.enable || cfg.userId != null;
        message = "${namespace}.xray-client.userId must be set when mihomoBypass is enabled.";
      }
      {
        # 配置密文里是 __XRAY_UUID__，真值只有 prepare 服务注入；
        # 关掉注入等于让 xray 拿字面量当 uuid 启动。
        assertion = cfg.mihomoBypass.injectXraySockopt;
        message = "${namespace}.xray-client.mihomoBypass.injectXraySockopt 不能关闭：配置密文依赖 prepare 服务注入 UUID。";
      }
    ];

    age.secrets."xray-client-conf.json" = {
      file = "${mysecrets}/${cfg.configSecretFile}";
      owner = "xray-client";
      group = "xray-client";
      mode = "0400";
    };

    # UUID 与配置分离（同 miho 的 relay/*）：配置里只有占位符，
    # 真值在 prepare 服务里注入到 /run/xray-client/config.json。
    age.secrets."relay/xray-uuid" = {
      file = "${mysecrets}/${cfg.uuidSecretFile}";
    };

    users.groups.xray-client = {
      gid = cfg.userId;
    };
    users.users.xray-client = {
      isSystemUser = true;
      uid = cfg.userId;
      group = "xray-client";
      description = "xray client service user";
    };

    environment.systemPackages =
      [ cfg.package ]
      ++ lib.optionals cfg.mihomoBypass.enable [
        pkgs.iproute2
        pkgs.jq
      ];

    systemd.tmpfiles.rules = lib.mkIf cfg.mihomoBypass.injectXraySockopt [
      "d /run/xray-client 0750 xray-client xray-client - -"
    ];

    systemd.services.xray-client = {
      description = "Xray client SOCKS proxy";
      after = [ "network-online.target" "run-agenix.d.mount" "nftables.service" ];
      wants = [ "network-online.target" "nftables.service" ];
      requires = [ "run-agenix.d.mount" ];
      # iproute2 只给 ensure-routing 用；其余是 prepare 脚本的外部命令。
      path = preparePath ++ lib.optionals cfg.mihomoBypass.enable [ pkgs.iproute2 ];
      wantedBy = [ "multi-user.target" ];
      # agenix 的路径是稳定的 /run/agenix/...，换密文内容时 unit 文本不变，
      # nixos-rebuild 不会重启服务。用内容哈希做触发器：只有这两份密文真的变了
      # 才重启，避免无关 secrets 变更连带重启。
      restartTriggers = [
        (builtins.hashFile "sha256" "${mysecrets}/${cfg.configSecretFile}")
        (builtins.hashFile "sha256" "${mysecrets}/${cfg.uuidSecretFile}")
      ];
      serviceConfig = {
        Type = "simple";
        User = "xray-client";
        Group = "xray-client";
        ExecStartPre = lib.optionals cfg.mihomoBypass.enable [
          "+${ensureRoutingScript}"
        ] ++ lib.optional cfg.mihomoBypass.injectXraySockopt "+${prepareConfigScript}";
        ExecStopPost = lib.optionals cfg.mihomoBypass.enable [
          "+${cleanupRoutingScript}"
        ];
        ExecStart = "${cfg.package}/bin/xray -config ${if cfg.mihomoBypass.injectXraySockopt then generatedConfigPath else secretPath}";
        Restart = "on-failure";
        RestartSec = "3s";
        AmbientCapabilities = lib.optional cfg.mihomoBypass.injectXraySockopt "CAP_NET_ADMIN";
        CapabilityBoundingSet = lib.optional cfg.mihomoBypass.injectXraySockopt "CAP_NET_ADMIN";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadWritePaths = lib.optional cfg.mihomoBypass.injectXraySockopt "/run/xray-client";
        ReadOnlyPaths = [ secretPath ];
      };
    };

    # v6 冗余腿的自愈：每 15 分钟重算一次地址，渲染结果变了才重启服务。
    # 关掉 v6Fallback 时两个单元都不生成。
    systemd.services."xray-client-v6-refresh" = lib.mkIf cfg.v6Fallback.enable {
      description = "重算 xray v6 冗余腿的地址（变了才重启）";
      after = [
        "network-online.target"
        "xray-client.service"
      ];
      wants = [ "network-online.target" ];
      # 与 xray-client 的 ExecStartPre 跑同一份脚本，所以用同一份 PATH。
      path = preparePath;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${refreshV6Script}";
      };
    };

    systemd.timers."xray-client-v6-refresh" = lib.mkIf cfg.v6Fallback.enable {
      description = "定时重算 xray v6 冗余腿的地址";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "15min";
        AccuracySec = "1min";
        Unit = "xray-client-v6-refresh.service";
      };
    };
  };
}
