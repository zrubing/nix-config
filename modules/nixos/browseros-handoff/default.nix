# BrowserOS neo 人工接管链接 helper：`neo-takeover-url`。
#
# agent 遇到登录/验证码/2FA 时把当前主机的接管地址发给用户，等用户登录后
# 再继续原任务（非阻塞）。不把 zen14/nova13 的 IP/端口写进共享提示词：
# 地址由当前主机实际启用的 BrowserOS 模块推导，两台机器都装同一个命令。
#
# 为什么不用阻塞式 request_human_help 做登录交接：
#   claw-server 0.0.104 的 help 请求按 75s 分块等待且按 MCP session 存
#   （browseros-ai/BrowserOS#4031）。DSH MCP client 默认 toolCallTimeoutMs
#   是 60s，会在第一段等待中被 REQUEST_TIMEOUT 打断，而且残留的 help 请求
#   在服务端不可重连（上游修复 PR #4035 尚未合并）。登录流程因此走本命令：
#   发链接 → 结束本轮 → 用户回复后再重新 snapshot 重试。
{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.browseros-handoff;
  preview = config.${namespace}.neo-preview;
  neoContainer = config.${namespace}.browseros-neo-container;
  podmanContainer = config.${namespace}.browseros-container;
  headless = config.${namespace}.browseros-headless;

  # 优先级：
  #   1) neo-preview 且开了 /vnc 代理 → 对外可用的 ET 地址（手机/跨机也能打开）；
  #   2) 只有本机容器 noVNC → loopback viewer 端口；
  #   3) browseros-headless 的宿主 noVNC。
  takeoverUrl =
    if preview.enable && preview.vnc.enable then
      "http://${preview.listenAddress}:${toString preview.port}/vnc/vnc.html?autoconnect=1&resize=scale"
    else if neoContainer.enable then
      "http://127.0.0.1:${toString neoContainer.viewerPort}/vnc.html?autoconnect=1&resize=scale"
    else if headless.enable && headless.vnc.enable then
      "http://127.0.0.1:${toString headless.vnc.webPort}/vnc.html?autoconnect=1&resize=scale"
    else if podmanContainer.enable then
      # browseros-container 走 host 网络，6080 是容器里 noVNC 的固定端口；
      # 非 loopback 已由模块里的 nftables 挡住。
      "http://127.0.0.1:6080/vnc.html?autoconnect=1&resize=scale"
    else
      null;
in
{
  options.${namespace}.browseros-handoff = with lib; {
    enable = mkEnableOption "Install neo-takeover-url (host-aware BrowserOS neo human takeover URL)";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = takeoverUrl != null;
        message = "${namespace}.browseros-handoff.enable = true，但没有启用任何带 viewer 的 BrowserOS 模块";
      }
    ];

    environment.systemPackages = [
      (pkgs.writeShellScriptBin "neo-takeover-url" ''
        set -eu
        printf '%s\n' ${lib.escapeShellArg (if takeoverUrl == null then "" else takeoverUrl)}
      '')
    ];
  };
}
