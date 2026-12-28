# forge: T3 Code's Claude Code + Codex providers use the prometheus hub
# (hosts/forge/prometheus) instead of forge's own logins, like atlas
# (dotfiles-nix darwin/agents/prometheus-client.nix). `ai-hub on` only touches
# the hub keys in ~/.claude/settings.json and ~/.codex/config.toml. The access
# key lives in ~/.config/prometheus/access-key (0600, never in the store).
# Revert: `ai-hub off` + drop this import.
{
  pkgs,
  inputs,
  ...
}: let
  username = "nschmid10049";
  homeDir = "/Users/${username}";
  aiHub = pkgs.callPackage "${inputs.dotfiles-src}/darwin/packages/ai-hub" {};
in {
  environment.systemPackages = [aiHub];

  system.activationScripts.postActivation.text = ''
    if [ -r "${homeDir}/.config/prometheus/access-key" ]; then
      sudo -u ${username} HOME="${homeDir}" ${aiHub}/bin/ai-hub on || echo "prometheus-client: ai-hub on failed" >&2
    else
      echo "prometheus-client: no ${homeDir}/.config/prometheus/access-key, leaving Claude/Codex configs alone" >&2
    fi
  '';
}
