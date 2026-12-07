# xwayland-satellite 0.8.3（取自 nixpkgs-unstable）+ 混合 DPI 的 max-scale 补丁。
#
# 补丁的核心约定：每个输出的 scale 由合成器自己的 per-output 数据推出来
# （wl_output.mode 的物理像素 / xdg_output.logical_size），X11 全局 scale 取
# 其中最大值，所有 X11 几何只由 sync_x11_geometry 一处重算。
# 不要再“从窗口的 wp_fractional_scale preferred_scale 学输出 scale”：那条路
# 有时序竞争（preferred_scale 可能早于 wl_surface.enter，且 surface 会跨输出
# 移动），猜错一次整屏缩放任错方向，而且没有任何东西能把它改回来。
#
# 第二条约定：几何（位置和尺寸）的权威同样只有合成器。映射后的 toplevel 发来的
# ConfigureRequest 不再执行，改成回一个“当前几何”的合成 ConfigureNotify。
# 上游会把 WIDTH/HEIGHT 直接转发下去，于是客户端能让窗口比合成器给的 tile 还大：
# X11 Emacs 建第一帧时会按屏幕高度请求尺寸（1124x1784），叠加 25px 服务端标题栏
# 就是 1045 逻辑像素，超出 1028 的屏幕，niri 要过 39ms 到 2.8s 才把 configure
# 打回来，这期间窗口底边就悬在屏幕外。popup 和未映射窗口不受影响（它们的几何
# 本来就由客户端决定）。
#
# 为什么不再用 niri-flake 的 `xwayland-satellite-unstable`：
# niri-flake 上游自 2026-08-04 起停更（sodiboo 本人最后一次提交是 2026-01-04，
# 之后全是机器人 lock 更新），它自带的 xwayland-satellite input 冻在 0.8.2
# （Supreeeme 主线 2026-07-22）。nixpkgs-unstable 目前是 0.8.3，直接复用它的
# 包定义即可拿到上游三个月的修复，且比 niri-flake 多 man page / libxcb。
#
# 覆盖 `pkgs.xwayland-satellite` 本身而不是另起 `-patched` 之类的名字：
# 同一概念只留一个属性，避免再出现“到底在用哪个包”的歧义。
{
  channels,
  ...
}:
final: prev: {
  xwayland-satellite = channels.nixpkgs-unstable.xwayland-satellite.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./mixed-dpi-max-scale.patch ];
  });
}
