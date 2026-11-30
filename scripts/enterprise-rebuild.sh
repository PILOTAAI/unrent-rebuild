#!/usr/bin/env bash
# Rebuilds a published Unrent Enterprise release bundle and checks it byte for byte (README.md). It does NOT sign: the
# workflow (.github/workflows/enterprise-rebuild.yml) signs the rebuilt bundle keylessly only after this succeeded.
#
#   scripts/enterprise-rebuild.sh <version> <unrent-checkout-at-the-manifest's-commit> <out-dir>
#
# 1. The release's record on get.unrent.dev (/enterprise/records/<version>.json; PILOTAAI/unrent is internal, so this is
#    how this repository sees a release): the bundle's SHA-256, its first signature, its manifest and the console's
#    attestation. The bundle itself is never published here or there: only an install with a download token gets it.
# 2. The checkout is PILOTAAI/unrent at the commit the manifest names, and that commit is on its main.
# 3. The first signature is a message signature over exactly the record's SHA-256 (its identity, Rekor proof and
#    certificate are checked over the rebuilt bytes below, with the installer's own verifier, and with cosign in the
#    workflow).
# 4. Rebuilds with the checkout's own scripts/enterprise-release-build.sh, every input from the manifest: the agent
#    releases from get.unrent.dev (2-of-2, verified with the agent's own verifier), the release it follows from THIS
#    repository's release of it (the manifest it rebuilt byte for byte and countersigned; none: not signing); the
#    console's attestation must be enterprise-release.yml's on PILOTAAI/unrent main at that commit over the rebuilt
#    console (gh attestation verify, GitHub-hosted only); then it goes in and the bundle is packed.
# 5. The rebuilt manifest must be the record's byte for byte, the rebuilt bundle's SHA-256 the record's, and the first
#    signature must verify over the rebuilt bytes (the installer's `bundle verify --only release`). Otherwise it fails and
#    lists the files that differ.
#
# Environment: RELEASES_BASE (default https://get.unrent.dev), GH_TOKEN and GITHUB_REPOSITORY (this repository's own
# releases; the attestation check). Writes <out>/unrent-enterprise-<version>.tar with its .release.sigstore.json, and
# <out>/manifest.json.
set -euo pipefail
V=${1:?version} SRC=$(cd "${2:?unrent checkout}" && pwd) OUT=${3:?out dir}
BASE=${RELEASES_BASE:-https://get.unrent.dev}
SELF=${GITHUB_REPOSITORY:?this repository}
printf '%s\n' "$V" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$' || { echo "enterprise-rebuild: bad version '$V'" >&2; exit 2; }
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
REC="$OUT/record"
rm -rf "$REC" "$OUT/tree"
mkdir -p "$REC"
TAR="unrent-enterprise-$V.tar"

echo "== the record of enterprise $V ($BASE)"
curl -fsS --retry 5 --retry-all-errors -o "$REC/record.json" "$BASE/enterprise/records/$V.json"
jq -e --arg v "$V" '.format == "unrent-enterprise-record/1" and .version == $v and (.commit | test("^[0-9a-f]{40}$")) and (.bundle.sha256 | test("^[0-9a-f]{64}$")) and (.signatures.release | type == "string") and (.manifest | type == "string") and (.console_attestation | type == "string")' "$REC/record.json" >/dev/null \
  || { echo "enterprise-rebuild: $BASE/enterprise/records/$V.json is not a record of $V" >&2; exit 1; }
jq -j .manifest "$REC/record.json" > "$REC/manifest.json"
jq -j .console_attestation "$REC/record.json" > "$REC/unrent-console.sigstore.json"
jq -r '.signatures.release' "$REC/record.json" > "$REC/release.sigstore.json"
commit=$(jq -r .commit "$REC/record.json")
want=$(jq -r .bundle.sha256 "$REC/record.json")
[ "$(jq -r .version "$REC/manifest.json")" = "$V" ] && [ "$(jq -r .commit "$REC/manifest.json")" = "$commit" ] \
  || { echo "enterprise-rebuild: the record's manifest is not $V at $commit" >&2; exit 1; }
# The first signature names the record's digest (a cosign message signature).
[ "$(jq -r '.messageSignature.messageDigest | select(.algorithm == "SHA2_256") | .digest' "$REC/release.sigstore.json" | base64 -d | od -An -tx1 | tr -d ' \n')" = "$want" ] \
  || { echo "enterprise-rebuild: the first signature is not over the record's bundle ($want)" >&2; exit 1; }

echo "== source: PILOTAAI/unrent at $commit"
[ "$(git -C "$SRC" rev-parse HEAD)" = "$commit" ] || { echo "enterprise-rebuild: the checkout is not at $commit" >&2; exit 1; }
main=$(git -C "$SRC" rev-parse --verify --quiet refs/remotes/origin/main || git -C "$SRC" rev-parse --verify refs/heads/main)
git -C "$SRC" merge-base --is-ancestor "$commit" "$main" || { echo "enterprise-rebuild: $commit is not on PILOTAAI/unrent main" >&2; exit 1; }
echo "$commit is on main"

echo "== the inputs, from the manifest"
agents=$(jq -r '[.agents[].version] | join(" ")' "$REC/manifest.json")
# The AI bundles it ships (§5.10): the versions of the get/ai/bundles/<v>/ai-bundle.json files the manifest lists.
ai_bundles=$(jq -r '[.files[].path | capture("^get/ai/bundles/(?<v>ai-[0-9]{4}-[0-9]{2}-[0-9]{2}\\.[0-9]{1,3})/ai-bundle\\.json$").v] | join(" ")' "$REC/manifest.json")
security=$(jq -r .security "$REC/manifest.json")
min_previous=$(jq -r '.min_previous // ""' "$REC/manifest.json")
previous=$(jq -r '.previous // ""' "$REC/manifest.json")
prev_env=()
if [ -n "$previous" ]; then
  # The release it follows, as this repository rebuilt it byte for byte and countersigned it.
  mkdir -p "$OUT/previous"
  gh release download "enterprise-v$previous" --repo "$SELF" --pattern manifest.json --dir "$OUT/previous" --clobber \
    || { echo "enterprise-rebuild: $previous, the release $V follows, was not countersigned here; not signing" >&2; exit 1; }
  prev_env=(PREVIOUS_MANIFEST="$OUT/previous/manifest.json")
fi
echo "agents $agents; AI bundles ${ai_bundles:-none}; security $security; min_previous ${min_previous:-none}; previous ${previous:-none}"

echo "== rebuild (the checkout's scripts/enterprise-release-build.sh)"
env AGENT_RELEASES_BASE="$BASE" AI_BUNDLES="$ai_bundles" "${prev_env[@]}" bash "$SRC/scripts/enterprise-release-build.sh" "$OUT/tree" "$V" "$agents" "$security" "$min_previous" "$previous"
echo "== the console's attestation (enterprise-release.yml on PILOTAAI/unrent main, $commit), over the rebuilt console"
gh attestation verify "$OUT/tree/console/.well-known/unrent-console.json" --repo PILOTAAI/unrent --bundle "$REC/unrent-console.sigstore.json" \
  --signer-workflow PILOTAAI/unrent/.github/workflows/enterprise-release.yml --source-ref refs/heads/main --source-digest "$commit" \
  --deny-self-hosted-runners >/dev/null \
  || { echo "enterprise-rebuild: the console's attestation is not enterprise-release.yml's on main at $commit over this console; not signing" >&2; exit 1; }
node "$SRC/scripts/enterprise-bundle.mjs" attach-attestation "$OUT/tree" "$REC/unrent-console.sigstore.json"
node "$SRC/scripts/enterprise-bundle.mjs" pack "$OUT/tree" "$OUT/$TAR" >/dev/null

echo "== compare"
got=$(sha256sum "$OUT/$TAR" | cut -d' ' -f1)
if ! cmp -s "$OUT/tree/manifest.json" "$REC/manifest.json" || [ "$got" != "$want" ]; then
  echo "DIFFERENT: published $want, rebuilt $got"
  jq -r '.files[] | "\(.path) \(.sha256)"' "$REC/manifest.json" | sort > "$OUT/published.files"
  jq -r '.files[] | "\(.path) \(.sha256)"' "$OUT/tree/manifest.json" | sort > "$OUT/rebuilt.files"
  diff "$OUT/published.files" "$OUT/rebuilt.files" | sed -n 's/^[<>] /  differs: /p' | sort -u >&2 || true
  cmp -s "$OUT/tree/manifest.json" "$REC/manifest.json" || echo "  differs: manifest.json" >&2
  echo "enterprise-rebuild: the bundle is not reproducible from $commit; not signing" >&2
  exit 1
fi
cp "$REC/release.sigstore.json" "$OUT/$TAR.release.sigstore.json"
cp "$REC/manifest.json" "$OUT/manifest.json"
(cd "$SRC/tools/unrent-enterprise" && go run . bundle verify --only release "$OUT/$TAR")
echo "PASS: enterprise $V rebuilt byte for byte from $commit ($got); ready to sign $OUT/$TAR"
