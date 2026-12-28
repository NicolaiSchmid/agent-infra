# The history host's tailnet name, ports and backup target, as black's side
# needs them (history-shipping.nix). The host itself is built from the fleet
# repository (nunc-immo/compose-services, nixos/hosts/history); these values
# copy its ports.nix until black moves there (fleet plan, phase 3): change
# both together.
{
  host = "history.takaya-buri.ts.net";
  # black writes to the stores' own ports; agents read through the query
  # port; black's collector reads the node exporter (tailnet policy,
  # compose-services nixos/hosts/history/README.md, "Install").
  query = 8427;
  victoriametrics = 8428;
  victorialogs = 9428; # security and pre-split history
  operationalLogs = 9430;
  nodeExporter = 9100;
  # The history host's restic repository: a bucket of black's Garage,
  # reached over the tailnet through a proxy on black (history-shipping.nix,
  # history-backup-garage). The quota keeps the history from ever filling
  # black's disk (96 % full on 2026-12-15): a backup over it fails, visibly
  # (compose-services nixos/hosts/history/README.md, "Backups"). Raised by
  # commit as black frees space.
  backup = {
    blackHost = "black.takaya-buri.ts.net";
    garageProxyPort = 3910;
    bucket = "history-backups";
    quota = "20GiB";
    region = "garage";
  };
}
