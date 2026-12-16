# Lawn's preferred OAuth-only media compute (library/review video + grids, VideoToolbox).
# Scripts are vendored from NicolaiSchmid/lawn at the revision in
# lawn-media-worker/source.json (the repo is private, so no flake input).
# Runtime credentials are a media:proxy + media:review OAuth grant outside the Nix
# store; create it with `--login` before activating (runbooks/lawn-media-worker.md).
{
  pkgs,
  lib,
  ...
}: let
  user = "nschmid10049";
  stateDir = "/Users/${user}/Library/Application Support/lawn-media-worker";
  logDir = "/Users/${user}/Library/Logs/lawn-media-worker";
  manifest = builtins.fromJSON (builtins.readFile ./lawn-media-worker/source.json);
  hashesMatch = lib.all (name: builtins.hashFile "sha256" (./lawn-media-worker + "/${name}") == manifest.files.${name}) (builtins.attrNames manifest.files);
  scripts = assert lib.assertMsg hashesMatch "Lawn media worker vendor hashes differ from source.json";
    pkgs.runCommand "lawn-media-worker-scripts" {} ''
      mkdir -p $out/scripts $out/convex
      cp ${./lawn-media-worker/media-worker.mjs} $out/scripts/media-worker.mjs
      cp ${./lawn-media-worker/proxy-encode.mjs} $out/scripts/proxy-encode.mjs
      cp ${./lawn-media-worker/credential-lock.mjs} $out/scripts/credential-lock.mjs
      cp ${./lawn-media-worker/worker-transport.mjs} $out/scripts/worker-transport.mjs
      cp ${./lawn-media-worker/grid-render.mjs} $out/scripts/grid-render.mjs
      cp ${./lawn-media-worker/mediaThumbnails.ts} $out/convex/mediaThumbnails.ts
    '';
  worker = pkgs.writeShellScriptBin "lawn-media-worker" ''
    export FFMPEG=${pkgs.ffmpeg}/bin/ffmpeg
    export FFPROBE=${pkgs.ffmpeg}/bin/ffprobe
    exec ${pkgs.nodejs_24}/bin/node ${scripts}/scripts/media-worker.mjs \
      --url https://lawn.takaya-buri.ts.net/_actions \
      --credentials ${lib.escapeShellArg "${stateDir}/oauth.json"} \
      --worker-id forge --types media.review,media.proxy,media.thumbnails --fallback-after 0 --encoder videotoolbox "$@"
  '';
in {
  environment.systemPackages = [worker];
  system.activationScripts.postActivation.text = ''
    install -d -m 700 -o ${user} -g staff ${lib.escapeShellArg stateDir} ${lib.escapeShellArg logDir}
  '';
  launchd.daemons.lawn-media-worker.serviceConfig = {
    Label = "uno.lawn.media-worker";
    ProgramArguments = ["${worker}/bin/lawn-media-worker"];
    UserName = user;
    GroupName = "staff";
    RunAtLoad = true;
    KeepAlive = true;
    ThrottleInterval = 30;
    ExitTimeOut = 30;
    StandardOutPath = "${logDir}/stdout.log";
    StandardErrorPath = "${logDir}/stderr.log";
    ProcessType = "Standard";
  };
}
