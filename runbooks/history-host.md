# History host (IONOS SE VPS)

The history host is built, installed and deployed from the fleet
repository since 2026-12-16: `nunc-immo/compose-services`,
`nixos/hosts/history/` (runbook: `nixos/hosts/history/README.md`).

What stays here is black's side: the shippers and the backup bucket on
black's Garage (`hosts/black/history-shipping.nix`), and a copy of the
host's ports and backup target (`hosts/black/history-ports.nix`) that must
match the fleet's `nixos/hosts/history/ports.nix` until black moves to the
fleet repository (its plan, phase 3).
