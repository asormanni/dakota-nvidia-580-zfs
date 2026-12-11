#!/usr/bin/env bash
# Configures /etc/containers/policy.json + registries.d to require a
# valid cosign signature for images at ghcr.io/<vendor>.
#
# Usage: configure-signing-policy.sh <cosign-pub-key-path> [vendor]
set -euo pipefail

pubkey="$1"
vendor="${2:-asormanni}"

install -Dm0644 "${pubkey}" "/usr/lib/pki/containers/${vendor}.pub"

jq --arg repo "ghcr.io/${vendor}" --arg key "/usr/lib/pki/containers/${vendor}.pub" \
  '.transports.docker[$repo] = [
    {
      "type": "sigstoreSigned",
      "keyPath": $key,
      "signedIdentity": { "type": "matchRepository" }
    }
  ]' /etc/containers/policy.json > /tmp/policy.json.tmp
mv /tmp/policy.json.tmp /etc/containers/policy.json

install -Dm0644 /dev/stdin "/etc/containers/registries.d/ghcr.io-${vendor}.yaml" << EOF
docker:
  ghcr.io/${vendor}:
    use-sigstore-attachments: true
EOF
