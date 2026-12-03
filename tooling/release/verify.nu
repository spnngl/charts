#!/usr/bin/env nu
# Post-publish smoke test: run exactly the verification commands documented in
# the chart READMEs against the published artifact. Needs no secrets.
#   nu tooling/release/verify.nu <chart-name> <version>

use ../crdgen/config.nu [OCI_BASE OCI_HOST_PATH OWNER COSIGN_IDENTITY_REGEXP COSIGN_OIDC_ISSUER REPO_ROOT]
use ../crdgen/exec.nu [run-checked]

def step [what: string, cmd: closure] {
  print $"--> ($what)"
  let stdout = (run-checked $what $cmd)
  if not ($stdout | str trim | is-empty) { print $stdout }
}

# Verify a published chart version: pull, render, signature, attestations.
def main [
  chart: string # chart name, e.g. kyverno-crds
  version: string # published chart version
]: nothing -> nothing {
  let id = [--certificate-identity-regexp $COSIGN_IDENTITY_REGEXP --certificate-oidc-issuer $COSIGN_OIDC_ISSUER]
  let ref = $"($OCI_HOST_PATH)/($chart):($version)"
  let dir = (mktemp -d -t verify.XXXXXX)

  try {
    step $"helm pull ($OCI_BASE)/($chart) ($version)" { ^helm pull $"($OCI_BASE)/($chart)" --version $version -d $dir --untar }
    let pulled = ($dir | path join $chart)
    # A schema with top-level required values has no default render: use the
    # values ct installs with, from this checkout (same rule as pr.yml).
    let schema = ($pulled | path join values.schema.json)
    let values = if ($schema | path exists) and (open $schema | get -o required | default [] | is-not-empty) {
      [-f ($REPO_ROOT | path join charts $chart ci default-values.yaml)]
    } else { [] }
    step "chart renders" { ^helm template smoke $pulled ...$values }
    step "cosign verify (keyless)" { ^cosign verify ...$id $ref }
    step "cosign verify-attestation (SBOM, keyless)" { ^cosign verify-attestation ...$id --type spdxjson $ref }
    step "gh attestation verify (provenance)" { ^gh attestation verify $"oci://($ref)" --owner $OWNER }
    step "gh attestation verify (SBOM)" { ^gh attestation verify $"oci://($ref)" --owner $OWNER --predicate-type https://spdx.dev/Document/v2.3 }
    print $"OK ($ref)"
  } finally { rm -rf $dir }
}
