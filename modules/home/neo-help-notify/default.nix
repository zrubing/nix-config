{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.modules.neo-help-notify;

  # claw-server 的 /api/v1/help/events 是 SSE，data 里只有版本号
  # （实测请求挂起时 session 列表并不暴露 helpRequest）。所以不能靠
  # 查 sessions 判断，收到非 0 版本就通知；v0 是连接时的握手。
  # 消息里带上当前 live session 名，方便点开 watch 页面对号入座。
  notify = pkgs.writeShellApplication {
    name = "neo-help-notify";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
    ];
    text = ''
      set -uo pipefail

      endpoint="''${NEO_PREVIEW_ENDPOINT:?missing NEO_PREVIEW_ENDPOINT}"
      target="''${NEO_NOTIFY_TARGET:-telegram}"
      subject="''${NEO_NOTIFY_SUBJECT:-BrowserOS-Neo}"

      state_dir="''${XDG_STATE_HOME:-$HOME/.local/state}/neo-help-notify"
      mkdir -p "$state_dir"
      last_file="$state_dir/last-version"
      last=$(cat "$last_file" 2>/dev/null || echo 0)

      log() { printf '%s neo-help-notify: %s\n' "$(date -Is)" "$*" >&2; }

      on_help() {
        local version="$1"
        case "$version" in
          "" | *[!0-9]*) return 0 ;;
        esac
        [ "$version" -gt 0 ] || return 0
        [ "$version" = "$last" ] && return 0
        printf '%s\n' "$version" > "$last_file"
        last="$version"

        local json name
        json=$(curl -sS --max-time 10 "$endpoint/api/v1/sessions" 2>/dev/null) || json='{}'
        name=$(printf '%s' "$json" | jq -r '
          [.items[]? | select(.status == "live" or .status == "running")][0]
          | (.name // .label // .slug // empty)
        ' 2>/dev/null) || name=""

        local msg="BrowserOS Neo 需要人工接管（help v''${version}）：''${name:-unknown session}
''${endpoint}/"
        local i
        for i in 1 2 3; do
          if command -v hermes >/dev/null 2>&1 &&
             hermes send --to "$target" --subject "$subject" "$msg" >/dev/null 2>&1; then
            log "notified help v''${version} (attempt $i)"
            return 0
          fi
          sleep 2
        done
        log "notify failed for help v''${version}"
      }

      while :; do
        log "subscribe ''${endpoint}/api/v1/help/events"
        while IFS= read -r line; do
          case "$line" in
            event:\ help*)
              IFS= read -r data_line || data_line=""
              data="''${data_line#data:}"
              data="''${data# }"
              version=$(printf '%s' "$data" | jq -r '.version // 0' 2>/dev/null || echo 0)
              on_help "$version"
              ;;
          esac
        done < <(curl -sS -N --connect-timeout 5 --max-time 3600 \
          "$endpoint/api/v1/help/events" 2>/dev/null || true)
        log "sse disconnected; retry in 5s"
        sleep 5
      done
    '';
  };
in
{
  options.${namespace}.modules.neo-help-notify = with lib; {
    enable = mkEnableOption "Send a Hermes message when BrowserOS Neo requests human help";

    endpoint = mkOption {
      type = types.str;
      default = "http://10.144.200.3:9212";
      description = "neo-preview proxy base URL on the nova13 ali EasyTier address.";
    };

    target = mkOption {
      type = types.str;
      default = "telegram";
      description = "Hermes send target; see `hermes send --help`.";
    };

    subject = mkOption {
      type = types.str;
      default = "BrowserOS-Neo";
      description = "Subject line prepended to the message. 不要带空格：systemd 的 Environment 会把它拆成两项。";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.user.services.neo-help-notify = {
      Unit = {
        Description = "BrowserOS Neo human-help → Hermes notification";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Install.WantedBy = [ "default.target" ];
      Service = {
        ExecStart = "${notify}/bin/neo-help-notify";
        Restart = "always";
        RestartSec = 5;
        Environment = [
          "NEO_PREVIEW_ENDPOINT=${cfg.endpoint}"
          "NEO_NOTIFY_TARGET=${cfg.target}"
          "NEO_NOTIFY_SUBJECT=${cfg.subject}"
          "PYTHONPATH=${pkgs.python3Packages.python-telegram-bot}/${pkgs.python3.sitePackages}"
          "PATH=%h/.local/bin:/etc/profiles/per-user/%u/bin:/run/current-system/sw/bin:/usr/bin:/bin"
        ];
        UMask = "0077";
      };
    };
  };
}
