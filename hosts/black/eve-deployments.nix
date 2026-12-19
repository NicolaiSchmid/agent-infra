# The one eve-deployments revision black runs: the agent-source toolchain
# (hosts/black/agent-source.nix) and the hosted runner bundle
# (hosts/black/hosted-runner.nix). eve-deployments is private and this
# repository is public, so no source is vendored or fetched here: each value
# pins bytes the operator provisions on black. Bump all of them together:
# runbooks/black-agent-source.md, "Bump the eve-deployments pin".
{
  # Includes platform retention and the first native runner published to R2.
  revision = "be0ca1bcdca379a51a3e770ac6ba054587e2daac";
  # NAR hash of `git archive <revision>` unpacked (`nix hash path`).
  sourceHash = "sha256-f6IynPPGffozuwhNx/dLdzhGpWKZ9kwrWOlVPcDOgVE=";
  # fetchNpmDeps of that tree's package-lock.json (`prefetch-npm-deps`).
  npmDepsHash = "sha256-I7qC4awVQ9naCwXzqFb2TEqjFMqo280DcrMpSgm/VRg=";
  # The CI run and checksum of the private R2 bundle for the same revision.
  runner = {
    run = "50494049720";
    sha256 = "a120025ab9cd599e39bb8615b5e3188a49975faacba31a73e5e133ae6968ba6c";
  };
}
