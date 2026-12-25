# Nix owns the protocol-3 launcher; T3 owns the selected child runtime.
# Nightly also supports protocol 3. Keeping the manager independent of the
# child avoids upstream protocol-4 unit reconciliation rewriting Nix units.
{pkgs, version ? "0.1.9", baseDir}: let
  lib = pkgs.lib;
  platform = if pkgs.stdenv.hostPlatform.isDarwin then "darwin-arm64" else "linux-x64";
  releases = {
    "0.1.9" = {
      linux-x64 = "sha256-AUECUzXaM0dZzs2Ns0g+CXcvNgDKA2dGmFJOfZQpE2I=";
      darwin-arm64 = "sha256-fS64wGh7cMoDqdNUmDgYUtN5KYNYnoLR+xgxwI8LIwE=";
    };
    "0.1.10-nightly.20261116.4787" = {
      linux-x64 = "sha256-LJOlSHtc2Cl5JSH2Dk5J+gYSwbeTDNxfLJDnfvnF2hY=";
      darwin-arm64 = "sha256-QRj18ByAOwjzHis8InVdCM0yJgdtD8g0zswdIpPno04=";
    };
    "0.1.14-nightly.20261130.5492" = {
      linux-x64 = "sha256-xmrlr8rM6TYPX2FVdrMK3zKUIK5XM8Bf/QrA6/JcPGw=";
      darwin-arm64 = "sha256-A0HuApJPmgQ94/lxVbwrlTxSVR+lwGLQp97b0TYokBw=";
    };
    "0.1.16-nightly.20261211.6081" = {
      linux-x64 = "sha256-DIhvfwZDTeaorJaGFe/6fc40ByfQHz95xP5Qt64GUyk=";
      darwin-arm64 = "sha256-tXfYg6Solp6DVJe3h6xkKWEzyVKevn38CaXLZIMX2co=";
    };
    "0.1.17-nightly.20261217.6373" = {
      linux-x64 = "sha256-y03f9ux1B0uMwxwwIWmremCfORKmWDnRry+5PHpH3rY=";
      darwin-arm64 = "sha256-uCznTo6I6wbv+cgOa82gxT2qeBKAhvBueMhVWwx9FJY=";
    };
    "0.1.18-nightly.20261225.6787" = {
      linux-x64 = "sha256-Web/IEg7hEyy+A8c8a0K11iMobiriM4BEs18JES9qto=";
      darwin-arm64 = "sha256-LLOpfar60JCXSEoe5UmpfIynUL+8t2znc1CqalW8RWs=";
    };
  };
  unpack = release: pkgs.runCommand "t3-runtime-${release}-${platform}" {
    nativeBuildInputs = [pkgs.gnutar pkgs.gzip];
    src = pkgs.fetchurl {
      url = "https://github.com/pingdotgg/t3code/releases/download/v${release}/t3-${release}-${platform}.tar.gz";
      hash = releases.${release}.${platform};
    };
  } ''
    mkdir -p "$out"
    tar -xf "$src" -C "$out" --strip-components=1
    test -x "$out/t3"
    printf '%s\n' ${lib.escapeShellArg release} > "$out/.install-complete"
  '';
  launcher = unpack "0.1.9";
  runtime = unpack version;
in {
  inherit launcher runtime;
  bootstrap = pkgs.writeShellScript "t3code-bootstrap" ''
    export PATH=${lib.makeBinPath [pkgs.coreutils pkgs.jq]}:$PATH
    exec ${pkgs.bash}/bin/bash ${./t3-bootstrap.sh} \
      ${lib.escapeShellArg baseDir} ${runtime} ${lib.escapeShellArg version}
  '';
  command = "${launcher}/t3 __service-launcher";
}
