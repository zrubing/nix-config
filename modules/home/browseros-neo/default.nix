# BrowserOS neo 常驻为 systemd 用户单元（GUI 实例，仅 zen14 这类有桌面会话的主机）。
#
# ⚠️ zen14 已不再用本模块：它现在跑 headless 容器（宿主无窗口，见
# modules/nixos/browseros-neo-container）。本模块是"没有容器运行时的桌面机"
# 那条退路，也可以当作 GUI 排障的入口；两条路都要 127.0.0.1:9010，不能同时开。
#
# 为什么必须由单元托管：neo 的 MCP server 是**浏览器进程自己起的**
# （127.0.0.1:9010/mcp，见 modules/home/mcp-servers/servers.nix）。浏览器不在
# 进程里 → 端口不存在 → dsh / pi / codex 的 mcp-client 只能报
# `server is disconnected`。它又是纯 GUI 程序：nixpkgs 没有对应 service，
# 上游也不发 unit。过去只能手动开窗口，于是"agent 浏览器有没有工具"取决于
# 人此刻有没有点开它 —— 这个模块把这个不确定性消掉。
#
# 绑 graphical-session.target 而不是 niri 的 spawn-at-startup：崩溃能被
# Restart 拉回，也不会被会话里某个进程组的退出带走（同 modules/home/noctalia
# 的取舍，那边注释已记过这两条理由）。
#
# Restart=always 而不是 on-failure：关窗是**正常退出**（exit 0），on-failure
# 下单元就此停在 inactive、MCP 端口跟着消失，正是本模块要消除的故障模式。
# 代价是关窗会立刻重开；要它真正消失用 `systemctl --user stop browseros-neo`
# （systemd 的 stop 不触发 Restart），或 `systemctl --user disable --now`。
#
# 依赖已登录的 profile（~/.config/browser-claw）：那是浏览器自己的数据目录，
# 本模块不碰、不备份、不进 nix store。
#
# ── 端口：实测出来的事实（zen14，2026-12-11）─────────────────────────────
# 三个端口的归属（`ss -ltnp` 实测，不是推测）：
#   9010 proxy  —— **浏览器进程自己** listen，MCP 入口，也是唯一对外契约
#   9110 cdp    —— 浏览器 listen，claw-server 反过来连它
#   9210 server —— claw-server listen，9010 的 /mcp 转发到它
#
# 1) 浏览器会把自己搬出本单元的 cgroup：Chromium 通过会话总线调
#    StartTransientUnit 建 app-org.chromium.Chromium-<pid>.scope
#    （上游 SetSystemdScopeUnitNameForXdgPortal），实测浏览器进程就在那个
#    scope 里，不在 browseros-neo.service 里。stop 仍然收得干净——bwrap 的
#    --die-with-parent 会把浏览器带走，claw-server 随之中止；实测 stop 之后
#    9010/9110/9210 全部关闭，没有残留进程。所以不需要 ExecStopPost 补刀。
#
# 2) 崩溃重启会带出**端口漂移**，原因是 TIME-WAIT 而不是活进程：
#    kill -9 之后上一轮的连接留在 9210（实测 4 条 TIME-WAIT）和 9211（8 条），
#    BrowserClaw 的 bind 不带 SO_REUSEADDR，撞上就顺延到下一个端口，并把结果
#    **写回 config.json**。连续两次 kill -9 后实测 config 从 9210 → 9211 → 9212。
#
# 3) 漂移对本机**不影响可用性**：9010 由浏览器本体监听，三次崩溃重启都稳定在
#    9010；/mcp 是代理，按 config 里的 server 端口转发，所以 server 漂到 9212
#    时 browser.pages.list 依然正常（实测）。本机没有 neo-preview（那在 nova13），
#    没有任何消费者写死 9210。
#
# 结论：本模块只做一件事——每次启动把 config.json 的端口钉回 9010/9110/9210，
# 让漂移不跨重启累积。不做 kill、不做"等端口空出"的循环：那套只对
# 写死 9210 的消费者（neo-preview）有必要，repo 里由 browseros-headless 的
# portGuard 负责；真要在本机也上 preview，正确做法是换 browseros-container。
{
  config,
  pkgs,
  namespace,
  lib,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.browseros-neo;

  configFile = "${config.home.homeDirectory}/.config/browser-claw/.browseros/config.json";

  # 端口是 BrowserClaw 的运行期状态（它会写回 config.json）。启动前钉回固定值，
  # 等价于 systemd.tmpfiles 之于别的服务状态：把应用自己改过的声明式配置还原。
  # 只在文件存在且是合法 JSON 时动手；写不进去就让 unit 启动失败，而不是静默
  # 带着漂移往下跑。
  pinPorts = pkgs.writeShellApplication {
    name = "browseros-neo-pin-ports";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      set -eu
      config="$1"
      [ -s "$config" ] || exit 0
      jq -e . >/dev/null 2>&1 < "$config" || exit 0

      tmp="$(mktemp "$config.XXXXXX")"
      if jq '.ports = {"cdp": 9110, "proxy": 9010, "server": 9210}' "$config" > "$tmp"; then
        chmod --reference="$config" "$tmp"
        mv -f "$tmp" "$config"
      else
        rm -f "$tmp"
        exit 1
      fi
    '';
  };
in
{
  options.${namespace}.browseros-neo = with types; {
    enable = mkBoolOpt false "Enable BrowserOS neo as a per-user service (MCP on 127.0.0.1:9010)";
  };

  config = mkIf cfg.enable {
    systemd.user.services.browseros-neo = {
      Unit = {
        Description = "BrowserOS neo (agent browser, MCP 127.0.0.1:9010)";
        BindsTo = [ "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
        Requisite = [ "graphical-session.target" ];

        # 兜住一种会看起来很诡异的循环：如果同一份 profile 已被别的进程占着
        # （比如手动开过一份），新进程会在 Chromium 单例锁上直接以 0 退出，
        # Restart=always 于是每 5s 重开一次。3 次/60s 之后单元进 failed，
        # journal 里留下原因，而不是无声地反复弹窗。
        StartLimitIntervalSec = 60;
        StartLimitBurst = 3;
      };

      Install.WantedBy = [ "graphical-session.target" ];

      Service = {
        ExecStartPre = lib.escapeShellArgs [
          (lib.getExe pinPorts)
          configFile
        ];
        ExecStart = lib.getExe pkgs.${namespace}.browseros-neo;
        Restart = "always";
        RestartSec = 5;
        StandardOutput = "journal";
        StandardError = "journal";
      };
    };
  };
}
