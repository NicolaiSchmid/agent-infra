{pkgs}:
pkgs.buildNpmPackage {
  pname = "hovod";
  version = "1.0.4-forge";
  src = pkgs.fetchFromGitHub {
    owner = "Synapsr";
    repo = "Hovod";
    rev = "333683eda7ca961384d26adaef71d68805145197";
    hash = "sha256-0rjfgu/hzV79N32FSAsl6tOj91GWzIWxal/YC0X3H6A=";
  };
  patches = [
    ./hovod/patches/progressive.patch
    ./hovod/patches/videotoolbox.patch
  ];
  nodejs = pkgs.nodejs_22;
  npmDepsHash = "sha256-6SSU1o1vFUmForbNabv/x0YACxtK4oP24EiI+3Vif5A=";
  npmFlags = ["--no-audit" "--no-fund"];
  npmBuildScript = "build";
  # Keep the workspace layout: @hovod/db is a workspace symlink and the API
  # locates dashboard/dist and db/migrations relative to its compiled module.
  installPhase = ''
    runHook preInstall
    mkdir -p "$out/lib/hovod"
    cp -R apps packages node_modules package.json package-lock.json "$out/lib/hovod/"
    runHook postInstall
  '';
  meta = {
    description = "Native Hovod API, dashboard and progressive VideoToolbox worker";
    license = pkgs.lib.licenses.mit;
    platforms = ["aarch64-darwin"];
  };
}
