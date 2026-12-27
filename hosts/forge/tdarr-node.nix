# Tdarr node "forge": VideoToolbox encodes for the Tdarr server on tower
# (http://100.64.0.99:8266), e.g. the 1080p SDR fallback copies of 4K/HDR movies.
#
# It is a mapped node: the server's /media is tower's guest `media` SMB share, mounted
# at ${homeDir}/Tdarr/mnt/media, and /temp is a local cache. The Tdarr_Node build lives
# in ${homeDir}/Tdarr/Tdarr_Node (not the Nix store) because the server auto-updates
# nodes to its own version. Activation downloads it when missing. See runbooks/tdarr-forge.md.
{
  pkgs,
  lib,
  ...
}: let
  user = "nschmid10049";
  homeDir = "/Users/${user}";
  base = "${homeDir}/Tdarr";
  mountPoint = "${base}/mnt/media";
  logDir = "${homeDir}/Library/Logs/tdarr-node";
  version = "3.14.00";
  nodeConfig = pkgs.writeText "Tdarr_Node_Config.json" (builtins.toJSON {
    nodeName = "forge";
    serverURL = "http://100.64.0.99:8266";
    serverIP = "100.64.0.99";
    serverPort = "8266";
    handbrakePath = "";
    ffmpegPath = "";
    mkvpropeditPath = "";
    nodeType = "mapped";
    unmappedNodeCache = "${base}/unmappedNodeCache";
    logLevel = "INFO";
    priority = -1;
    cronPluginUpdate = "";
    apiKey = "";
    maxLogSizeMB = 10;
    pollInterval = 2000;
    startPaused = false;
    pathTranslators = [
      {
        server = "/media";
        node = mountPoint;
      }
      {
        server = "/temp";
        node = "${base}/cache";
      }
    ];
  });
  run = pkgs.writeShellScript "tdarr-node" ''
    set -u
    # Wait for tower's SMB share; launchd restarts us if the node exits.
    until /sbin/mount | /usr/bin/grep -q " on ${mountPoint} "; do
      /sbin/mount_smbfs -o nobrowse //guest:@100.64.0.99/media ${lib.escapeShellArg mountPoint} 2>&1 || /bin/sleep 30
    done
    /bin/cp -f ${nodeConfig} ${lib.escapeShellArg "${base}/configs/Tdarr_Node_Config.json"}
    /bin/chmod 644 ${lib.escapeShellArg "${base}/configs/Tdarr_Node_Config.json"}
    cd ${lib.escapeShellArg base}
    exec ./Tdarr_Node/Tdarr_Node
  '';
in {
  system.activationScripts.postActivation.text = ''
    install -d -m 755 -o ${user} -g staff ${lib.escapeShellArg base} ${lib.escapeShellArg "${base}/mnt"} \
      ${lib.escapeShellArg mountPoint} ${lib.escapeShellArg "${base}/configs"} ${lib.escapeShellArg "${base}/cache"} \
      ${lib.escapeShellArg logDir}
    if [ ! -x ${lib.escapeShellArg "${base}/Tdarr_Node/Tdarr_Node"} ]; then
      echo "Installing Tdarr_Node ${version}..."
      tmp=$(mktemp -d)
      ${pkgs.curl}/bin/curl -fsSL -o "$tmp/node.zip" https://storage.tdarr.io/versions/${version}/darwin_arm64/Tdarr_Node.zip
      ${pkgs.unzip}/bin/unzip -q "$tmp/node.zip" -d ${lib.escapeShellArg "${base}/Tdarr_Node"}
      chown -R ${user}:staff ${lib.escapeShellArg "${base}/Tdarr_Node"}
      rm -rf "$tmp"
    fi
  '';
  launchd.daemons.tdarr-node.serviceConfig = {
    Label = "io.tdarr.node";
    ProgramArguments = ["${run}"];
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
