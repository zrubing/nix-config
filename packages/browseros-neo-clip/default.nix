# neo-clip —— 把一段文本推进 browseros-neo 容器里那个 X display 的 CLIPBOARD。
#
# 存在的理由：容器里的浏览器跑在 Xvfb 上，宿主唯一通路是 noVNC（见
# modules/nixos/browseros-neo-container）。noVNC 1.7 的剪贴板面板能通，但要
# 「点图标 → 打开隐藏面板 → 粘进 textarea → 让 textarea **失焦**（它的发送钩子
# 挂在 change 事件上，不是 input）→ 再点回远端按 Ctrl+V」五步，漏一步就是
# 「粘不进去」的观感。这条命令直接发 noVNC 用的同一条 RFB ClientCutText，
# 宿主侧少四步，也不依赖前端版本。
#
# 实现用的协议细节、编码选择、凭据边界都写在 clip.py 的文件头里。
#
# 端口与模块的 viewerPort 耦合：独立使用时默认 6080；装到系统上时由
# modules/nixos/browseros-neo-container 的 writeShellScriptBin 包装注入
# `--port <viewerPort>`，所以平时不用记端口。
{
  writeShellApplication,
  python3,
  wl-clipboard,
}:

writeShellApplication {
  name = "neo-clip";

  # wl-clipboard 只是为了「不带参数时读宿主剪贴板」这一条路；xclip/xsel 若在
  # PATH 里也会被 clip.py 依次尝试。
  runtimeInputs = [
    python3
    wl-clipboard
  ];

  text = ''
    exec python3 ${./clip.py} "$@"
  '';

  meta = {
    description = "把文本推进 browseros-neo 容器的 X CLIPBOARD（在 noVNC 里 Ctrl+V 粘贴）";
    mainProgram = "neo-clip";
  };
}
