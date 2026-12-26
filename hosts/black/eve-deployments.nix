# The one eve-deployments revision black runs: the agent-source toolchain
# (hosts/black/agent-source.nix) and the hosted runner bundle
# (hosts/black/hosted-runner.nix). eve-deployments is private and this
# repository is public, so no source is vendored or fetched here: each value
# pins bytes the operator provisions on black. Bump all of them together:
# runbooks/black-agent-source.md, "Bump the eve-deployments pin".
{
  # eve-deployments #137 (the runner reads June's typed target-run-ended code
  # and ends a cost-cap-stopped delivery as cancelled), on top of #135 and #136.
  revision = "c8e7bab65e965a8e8c9a57c71edc0830fbe2b36b";
  # NAR hash of `git archive <revision>` unpacked (`nix hash path`).
  sourceHash = "sha256-7sWByJ9vRR7dBeOaThfvWy2hTyZ3VWcotFqKicXGMzg=";
  # fetchNpmDeps of that tree's package-lock.json (`prefetch-npm-deps`).
  npmDepsHash = "sha256-I7qC4awVQ9naCwXzqFb2TEqjFMqo280DcrMpSgm/VRg=";
  # The CI run and checksum of the private R2 bundle for the same revision.
  runner = {
    run = "51888983151";
    sha256 = "c4bfbf377bf0785372f591fe3c3db5269025d19aff1e4a497488369049eac0a2";
  };
}
