# The account is the parent login; its Black writer key has an exact-repository
# append-only forced command. Retention authority (prune/compact) lives on the
# history host (nunc-immo/compose-services nixos/hosts/history/storage-box-retention),
# never on Black.
let
  target = import ../storage-box-repository.nix;
in {
  services.productBackup = {
    enable = true;
    inherit (target) repository knownHosts;
    # The Mac's SSH key and the restore identity escrowed in Bitwarden
    # (runbooks/storage-box-product-recovery.md, "Restore identities").
    publicRecipients = [
      (builtins.readFile ./storage-box-recipient.pub)
      (builtins.readFile ./storage-box-escrow-recipient.pub)
    ];
  };
}
