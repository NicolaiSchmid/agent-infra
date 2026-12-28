# The one eve-deployments revision black runs: the agent-source toolchain
# (hosts/black/agent-source.nix) and the hosted runner bundle
# (hosts/black/hosted-runner.nix). eve-deployments is private and this
# repository is public, so no source is vendored or fetched here: each value
# pins bytes the operator provisions on black. Bump all of them together:
# runbooks/black-agent-source.md, "Bump the eve-deployments pin".
{
  # eve-deployments #138 (versioned workflow manifests: the builder forwards
  # manifest v1 to June, a versioned run reads its input from the first inbox
  # message and returns its result), on top of #137, #135 and #136.
  revision = "91a7a7577d2cfdf763d9f0734d93c76c888e0ecf";
  # NAR hash of `git archive <revision>` unpacked (`nix hash path`).
  sourceHash = "sha256-cdy2cBTtRGBwyNiV/QP/CrCLdtHvQ1CucPwdEYGSeYA=";
  # fetchNpmDeps of that tree's package-lock.json (`prefetch-npm-deps`).
  npmDepsHash = "sha256-I7qC4awVQ9naCwXzqFb2TEqjFMqo280DcrMpSgm/VRg=";
  # The CI run and checksum of the private R2 bundle for the same revision.
  runner = {
    run = "52381180403";
    sha256 = "13e151a6f9d615079d69de442f425557c91948f5394ffa308c7fbce91275580e";
  };
}
