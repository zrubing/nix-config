#!/usr/bin/env bash
set -euo pipefail

host="${1:-$(hostname)}"
cache="${CACHIX_CACHE:-zrubing}"
flake_dir="$(cd "$(dirname "$0")/.." && pwd)"

if [[ -z "${CACHIX_AUTH_TOKEN:-}" ]]; then
  env_file="${XDG_CONFIG_HOME:-$HOME/.config}/default.env"
  CACHIX_AUTH_TOKEN="$(grep -oP 'CACHIX_AUTH_TOKEN="\K[^"]+' "$env_file" || true)"
  if [[ -z "$CACHIX_AUTH_TOKEN" ]]; then
    echo "CACHIX_AUTH_TOKEN not found in env or $env_file" >&2
    exit 1
  fi
  export CACHIX_AUTH_TOKEN
fi

attr="nixosConfigurations.${host}.config.boot.kernelPackages.kernel"
out="$(nix eval --raw "${flake_dir}#${attr}.outPath")"
modules="$(nix eval --raw "${flake_dir}#${attr}.modules.outPath")"

for path in "$out" "$modules"; do
  if ! nix path-info "$path" >/dev/null 2>&1; then
    echo "kernel output not built locally: $path (run nixos-rebuild build/switch first)" >&2
    exit 1
  fi
done

exec nix run --quiet nixpkgs#cachix -- push "$cache" "$out" "$modules"
