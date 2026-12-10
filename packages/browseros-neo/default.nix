# BrowserOS neo：Chromium fork，把「已登录的真实浏览器」交给外部 agent（MCP）驱动，
# 每个 agent 拿独立 tab group。上游只发 AppImage / deb 预编译包。
#
# 为什么走 FHS（appimageTools.wrapType2）而不是 autoPatchelf：
# payload 是通用 Linux 构建，ELF interpreter 写死 /lib64/ld-linux-x86-64.so.2，
# 主二进制（521MB）没有 RUNPATH，依赖 glib/nss/cups/at-spi 等一批系统库。
# NixOS 没有 /lib64，给 521MB 的二进制打 patchelf 既慢又容易漏 dlopen 的库
# （libGL/libdrm/pipewire 都是运行时才打开）。当前 nixpkgs 的 wrapType2
# 就是 buildFHSEnv，默认 targetPkgs + multiPkgs 已覆盖 Chromium 全部 NEEDED。
#
# 版本号有两个来源，升级时都要改：
#   tag   = release tag（browserclaw/vX.Y.Z）
#   version = 资产文件名里的版本（可与 tag 不同，实测 v0.52.0 tag 配 v0.52.1.1 资产）
# hash 用同 release 的 SHA256SUMS-<version>.txt 核对，不要只信下载结果。
{
  lib,
  fetchurl,
  appimageTools,
}:

let
  pname = "browseros-neo";
  version = "0.52.1.1";
  tag = "browserclaw/v0.52.0";

  src = fetchurl {
    url = "https://github.com/browseros-ai/BrowserOS/releases/download/${tag}/BrowserOS_neo_v${version}_x64.AppImage";
    # 对应上游 SHA256SUMS-0.52.1.1.txt 里的
    # c62c050c1fd676287b11b203294ab05c8ee6ad8aefa2369aadbda0b37e1a1379
    hash = "sha256-xiwFDB/Wdih7EbIDKUqwXI7mrYrvojaarb2gs34aE3k=";
  };

  # 只取 desktop/icon，AppRun 由 wrapType2 自己再 extract 一份（同参数 → 同派生）。
  contents = appimageTools.extractType2 { inherit pname version src; };
in
appimageTools.wrapType2 {
  inherit pname version src;

  extraInstallCommands = ''
    # 上游 desktop 的 Exec 写的是 AppRun（AppImage 内部路径），换成 FHS 包装后的命令名。
    # Icon=browserclaw 保留原名，图标按 256x256 安装（上游 PNG 实测 256）。
    install -Dm444 ${contents}/browserclaw.desktop $out/share/applications/${pname}.desktop
    substituteInPlace $out/share/applications/${pname}.desktop \
      --replace-fail 'Exec=AppRun %U' 'Exec=${pname} %U'
    install -Dm444 ${contents}/browserclaw.png $out/share/icons/hicolor/256x256/apps/browserclaw.png
  '';

  meta = with lib; {
    description = "Chromium fork that lets your AI agents drive your logged-in browser (official release build)";
    homepage = "https://github.com/browseros-ai/BrowserOS";
    license = licenses.agpl3Only;
    sourceProvenance = [ sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = pname;
  };
}
