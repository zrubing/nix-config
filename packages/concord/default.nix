{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
}:

let
  version = "0.1.0+3";

  binaries = {
    x86_64-linux = {
      artifact = "concord-v0.1.0.3-x86_64-unknown-linux-gnu";
      hash = "sha256-N+JqPBHHq496BpZWG1/KMV+VS9S4WVIJ35FzyvdcdAs=";
    };
    aarch64-linux = {
      artifact = "concord-v0.1.0.3-aarch64-unknown-linux-gnu";
      hash = "sha256-sCYq6MtWaicbG6kpMsQf5q7YeZr2oiRxvV1Hu0GpIqY=";
    };
  };

  platform = binaries.${stdenv.hostPlatform.system}
    or (throw "Unsupported system: ${stdenv.hostPlatform.system}");
in
stdenvNoCC.mkDerivation {
  pname = "concord";
  inherit version;

  src = fetchurl {
    url = "https://github.com/concord-net/concord/releases/download/v0.1.0%2B3/${platform.artifact}";
    hash = platform.hash;
  };

  dontUnpack = true;

  installPhase = ''
    runHook preInstall

    install -Dm755 "$src" "$out/bin/concord"

    runHook postInstall
  '';

  meta = with lib; {
    description = "A Clash-profile-compatible proxy core written in Rust";
    homepage = "https://github.com/concord-net/concord";
    # GPL-3.0-or-later（README 与 README 的 License 段）
    license = licenses.gpl3Plus;
    mainProgram = "concord";
    platforms = builtins.attrNames binaries;
  };
}
