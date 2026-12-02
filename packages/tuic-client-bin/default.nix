{
  lib,
  stdenvNoCC,
  fetchurl,
}:

let
  version = "2.1.0";

  binaries = {
    x86_64-linux = {
      artifact = "tuic-client-x86_64-linux-musl";
      hash = "sha256-YaP8nqIKdQ1MxKpPBoCk8V2rgBx8iS3qZm/3mLqeWPw=";
    };
    aarch64-linux = {
      artifact = "tuic-client-aarch64-linux-musl";
      hash = "sha256-fpqDWXc4I2tSWLfw6/AmxyHJBDxNkIA9/swqolV0Qe4=";
    };
  };

  platform = binaries.${stdenvNoCC.hostPlatform.system}
    or (throw "Unsupported system: ${stdenvNoCC.hostPlatform.system}");
in
stdenvNoCC.mkDerivation {
  pname = "tuic-client";
  inherit version;

  src = fetchurl {
    url = "https://github.com/Itsusinn/tuic/releases/download/v${version}/${platform.artifact}";
    hash = platform.hash;
  };

  # 静态 pie musl 产物：没有任何动态依赖，patchELF / strip 只会把它改坏。
  dontUnpack = true;
  dontPatchELF = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    install -Dm755 "$src" "$out/bin/tuic-client"

    runHook postInstall
  '';

  meta = with lib; {
    description = "TUIC v2 client (Itsusinn fork) — SOCKS5 front for a TUIC relay";
    homepage = "https://github.com/Itsusinn/tuic";
    license = licenses.gpl3Plus;
    mainProgram = "tuic-client";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    sourceProvenance = with sourceTypes; [ binaryNativeCode ];
  };
}
