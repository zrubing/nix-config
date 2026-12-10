{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.neo-preview;

  # BrowserOS Neo 的 claw-server 只监听 127.0.0.1:9210：它没有鉴权，
  # 上游明确要求把端口留在 loopback 后面。手机和本机的 Hermes 都通过
  # ali EasyTier 网访问，所以这里只绑 ET 地址，不碰 0.0.0.0。
  #
  # 页面只读：列会话 + 定时刷新 /preview（JPEG）。登录/2FA/扫码需要真实
  # 输入，走 /vnc*（noVNC，接到 headless 实例的 Xvfb display）。
  # helpResolve.enable 时额外放行 POST .../help/resolve：人在 noVNC 里处理
  # 完后把控制权交还给 agent；其余 /api/* 写请求一律 403。官方容器里的
  # claw-server 0.0.93 没有 human-help 工具，这种部署把它关掉。
  # 鉴权边界是 ET 网络本身：Caddy 只做透传，不额外加账号。
  watchPage = pkgs.writeTextDir "index.html" ''
    <!doctype html>
    <html lang="zh">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>BrowserOS Neo</title>
    <style>
    :root { color-scheme: dark; }
    * { box-sizing: border-box; }
    body { margin: 0; font: 14px/1.4 system-ui, -apple-system, "Segoe UI", sans-serif; background: #111; color: #e8e8e8; }
    header { display: flex; gap: 8px; align-items: center; padding: 10px 12px; border-bottom: 1px solid #2a2a2a; position: sticky; top: 0; background: #111; z-index: 2; }
    header h1 { font-size: 15px; margin: 0; font-weight: 600; }
    #meta { flex: 1; color: #8a8a8a; font-size: 12px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    #takeover, #resolve { color: #e8e8e8; background: #1b1b1b; border: 1px solid #444; border-radius: 6px; padding: 6px 10px; font-size: 12px; text-decoration: none; white-space: nowrap; }
    #resolve:disabled { opacity: .5; }
    #action { color: #8a8a8a; font-size: 12px; }
    main { padding: 10px; }
    .row { display: flex; gap: 8px; align-items: center; margin-bottom: 8px; flex-wrap: wrap; }
    select { max-width: 100%; background: #1b1b1b; color: #e8e8e8; border: 1px solid #333; border-radius: 6px; padding: 6px 8px; font-size: 12px; }
    #state { color: #777; font-size: 12px; }
    #wrap { position: relative; background: #000; border: 1px solid #2a2a2a; border-radius: 8px; overflow: hidden; }
    #preview { display: block; width: 100%; height: auto; min-height: 180px; object-fit: contain; }
    #empty { position: absolute; inset: 0; display: none; align-items: center; justify-content: center; color: #777; font-size: 13px; }
    </style>
    </head>
    <body>
    <header>
      <h1>BrowserOS Neo</h1>
      <div id="meta">loading…</div>
    </header>
    <main>
      <div class="row">
        <select id="sessions"></select>
        <span id="state"></span>
      </div>
      ${lib.optionalString cfg.vnc.enable ''
      <div class="row">
        <a id="takeover" href="/vnc/vnc.html?autoconnect=1&amp;resize=scale" target="_blank" rel="noopener">接管</a>
        ${lib.optionalString cfg.helpResolve.enable ''<button id="resolve" type="button">交还控制</button>
        <span id="action"></span>''}
      </div>
      ''}
      <div id="wrap">
        <img id="preview" alt="preview">
        <div id="empty">no preview yet</div>
      </div>
    </main>
    <script>
    (function () {
      var sessions = [];
      var current = null;
      var $ = function (id) { return document.getElementById(id); };

      function setEmpty(text) {
        var e = $("empty");
        e.textContent = text;
        e.style.display = text ? "flex" : "none";
      }

      function renderSessions() {
        var sel = $("sessions");
        sel.innerHTML = "";
        sessions.forEach(function (s) {
          var o = document.createElement("option");
          o.value = s.sessionId;
          o.textContent = (s.name || s.label || s.slug || s.sessionId.slice(0, 8)) + " — " + (s.status || "");
          if (current && current.sessionId === s.sessionId) o.selected = true;
          sel.appendChild(o);
        });
        sel.style.display = sessions.length ? "" : "none";
      }

      function renderMeta() {
        if (!current) {
          $("meta").textContent = "no sessions";
          $("state").textContent = "";
          return;
        }
        $("meta").textContent = (current.name || current.label || current.slug || "") + " · " + (current.status || "");
        $("state").textContent = current.sessionId.slice(0, 8);
      }

      function loadSessions() {
        fetch("/api/v1/sessions", { cache: "no-store" }).then(function (r) {
          if (!r.ok) throw new Error("HTTP " + r.status);
          return r.json();
        }).then(function (j) {
          sessions = (j.items || []).filter(function (s) { return s.sessionId; });
          sessions.sort(function (a, b) { return (b.startedAt || 0) - (a.startedAt || 0); });
          var live = sessions.filter(function (s) {
            return s.status === "live" || s.status === "running";
          })[0];
          if (live) {
            current = live;
          } else if (!current || !sessions.some(function (s) { return s.sessionId === current.sessionId; })) {
            current = sessions[0] || null;
          }
          renderSessions();
          renderMeta();
        }).catch(function (e) {
          $("meta").textContent = "API error: " + e.message;
        });
      }

      function tick() {
        if (current) {
          var url = "/api/v1/sessions/" + encodeURIComponent(current.sessionId) + "/preview?ts=" + Date.now();
          var img = $("preview");
          img.onerror = function () { setEmpty("preview unavailable"); };
          img.onload = function () { setEmpty(""); };
          img.src = url;
        } else {
          setEmpty("waiting for a session");
        }
        setTimeout(tick, 1500);
      }

      $("sessions").addEventListener("change", function (e) {
        var id = e.target.value;
        current = sessions.filter(function (s) { return s.sessionId === id; })[0] || null;
        renderMeta();
      });

      var resolveBtn = $("resolve");
      if (resolveBtn) {
        resolveBtn.addEventListener("click", function () {
          if (!current) return;
          resolveBtn.disabled = true;
          $("action").textContent = "resolving…";
          fetch("/api/v1/sessions/" + encodeURIComponent(current.sessionId) + "/help/resolve", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: "{}"
          }).then(function (r) {
            return r.json().catch(function () { return {}; }).then(function (j) {
              if (!r.ok) throw new Error("HTTP " + r.status);
              $("action").textContent = j.resolved ? "已交还控制" : "没有待接管的请求";
            });
          }).catch(function (e) {
            $("action").textContent = "resolve 失败: " + e.message;
          }).then(function () {
            setTimeout(function () { resolveBtn.disabled = false; }, 1500);
          });
        });
      }

      loadSessions();
      setInterval(loadSessions, 10000);
      tick();
    })();
    </script>
    </body>
    </html>
  '';

  caddyfile = pkgs.writeText "neo-preview.Caddyfile" ''
    {
      admin off
      auto_https off
      persist_config off
      # SSE 长连接会让 graceful shutdown 一直等下去（实测把 systemd 拖到
      # TimeoutStopSec=90s 后 SIGKILL）。5s 后强制收尾，剩下的连接由
      # 客户端重连。
      grace_period 5s
    }

    http://${cfg.listenAddress}:${toString cfg.port} {
      # 必须显式 bind：只写站点地址时 Caddy 仍监听 :port（0.0.0.0），
      # 只按 Host 匹配，公网/局域网带着 Host 头就能打进来。
      bind ${cfg.listenAddress}
      # 只读：页面只看 sessions/preview，Hermes 只订阅 help/events。
      # 写接口只放行 help/resolve（交还控制），其余一律 403；接管走 noVNC。
      @read {
        method GET HEAD
        path /api/v1/sessions* /api/v1/help/events*
      }
      handle @read {
        reverse_proxy ${cfg.upstream} {
          # Hermes 要订阅 /api/v1/help/events（SSE），不能缓冲。
          flush_interval -1
        }
      }
      ${lib.optionalString cfg.helpResolve.enable ''
      # 唯一放行的写请求：人工在 noVNC 里处理完登录/2FA 后交还控制权。
      # 只匹配 resolve，别的 POST 仍落到下面的 403。
      @help_resolve {
        method POST
        path_regexp ^/api/v1/sessions/[^/]+/help/resolve$
      }
      handle @help_resolve {
        reverse_proxy ${cfg.upstream}
      }
      ''}      ${lib.optionalString cfg.vnc.enable ''
      # 人工接管：noVNC 静态页 + WebSocket。handle_path 去掉 /vnc 前缀后，
      # 页面里的相对路径（app/*、websockify）正好落到 upstream 的根。
      handle_path /vnc* {
        reverse_proxy ${cfg.vnc.upstream}
      }
      ''}
      handle /api/* {
        respond 403
      }
      handle {
        root * ${watchPage}
        file_server
      }
    }
  '';
in
{
  options.${namespace}.neo-preview = with lib; {
    enable = mkEnableOption "BrowserOS Neo read-only preview proxy on the ali EasyTier address";

    listenAddress = mkOption {
      type = types.str;
      description = ''
        绑定的地址，必须是本机 ali EasyTier 的地址（zen14 = 10.144.200.2，
        nova13 = 10.144.200.3）。
        不要填 0.0.0.0：claw-server 没有鉴权。
      '';
    };

    port = mkOption {
      type = types.port;
      default = 9212;
      description = "监听端口。";
    };

    upstream = mkOption {
      type = types.str;
      default = "127.0.0.1:9210";
      description = "BrowserOS Neo claw-server 的 loopback 地址。";
    };

    helpResolve = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          是否暴露 POST .../help/resolve（人工接管后交还控制）。需要
          claw-server 带 human-help 工具；官方容器 0.0.93 没有，设 false。
        '';
      };
    };

    vnc = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          暴露 /vnc* 给 noVNC（人工接管 headless 实例）。upstream 是
          browseros-headless 模块里 novnc 的 loopback 地址。
        '';
      };

      upstream = mkOption {
        type = types.str;
        default = "127.0.0.1:6080";
        description = "noVNC/websockify 的 loopback 地址。";
      };
    };

    extraAfterUnits = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        额外的启动依赖（同时进 wants 和 after）。headless 实例应该填
        browseros-headless.service：上游端口先就绪，页面首次打开不至于 502。
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.neo-preview-proxy = {
      description = "BrowserOS Neo preview proxy (ali EasyTier)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "easytier-${config.networking.hostName}-ali.service" ] ++ cfg.extraAfterUnits;
      after = [
        "network.target"
        "easytier-${config.networking.hostName}-ali.service"
      ] ++ cfg.extraAfterUnits;
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.caddy} run --config ${caddyfile} --adapter caddyfile";
        DynamicUser = true;
        StateDirectory = "neo-preview";
        Environment = [
          "HOME=/var/lib/neo-preview"
          "XDG_DATA_HOME=/var/lib/neo-preview/.local/share"
          "XDG_CONFIG_HOME=/var/lib/neo-preview/.config"
        ];
        Restart = "on-failure";
        RestartSec = "3s";
        # Caddyfile 里的 grace_period 已经限到 5s；这个兜底防止将来配置
        # 改回无限等待时又把 switch 拖到 90s 的 SIGKILL。
        TimeoutStopSec = 20;
      };
    };
  };
}
