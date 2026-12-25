# The one eve-deployments revision black runs: the agent-source toolchain
# (hosts/black/agent-source.nix) and the hosted runner bundle
# (hosts/black/hosted-runner.nix). eve-deployments is private and this
# repository is public, so no source is vendored or fetched here: each value
# pins bytes the operator provisions on black. Bump all of them together:
# runbooks/black-agent-source.md, "Bump the eve-deployments pin".
{
  # eve-deployments #135 (runner logs the real failure) and #136 (a cost-cap
  # stop ends one delivery, not the runner), on top of platform retention.
  revision = "4118435dd833e1a9afdeded468e2a6ffe534223a";
  # NAR hash of `git archive <revision>` unpacked (`nix hash path`).
  sourceHash = "sha256-kuRe6p6euvfbBRJVY2B4fjDe6t2bWxjUDE2uQfd83mA=";
  # fetchNpmDeps of that tree's package-lock.json (`prefetch-npm-deps`).
  npmDepsHash = "sha256-I7qC4awVQ9naCwXzqFb2TEqjFMqo280DcrMpSgm/VRg=";
  # The CI run and checksum of the private R2 bundle for the same revision.
  runner = {
    run = "51832439351";
    sha256 = "0f229b1ee838829bf42f381223615c136339fbda4991802b2636e7f7ae8fc1ad";
  };
}
