# unrent-rebuild

The second signature on every [Unrent](https://unrent.dev) agent release, and on every Enterprise release bundle.

## Architecture

The [architecture guide](docs/architecture.md) traces the primary provenance, verified dry run, scoped tag authority,
reproducible build, byte comparison, second Sigstore identity and customer update verifier. The
[interactive diagram](docs/architecture/unrent-rebuild.html) carries pinned source links.

![Unrent rebuild architecture](docs/architecture/unrent-rebuild.svg)

Unrent agents install an update only if **two independent keyless Sigstore signatures** verify over the tarball's
exact SHA-256 (2-of-2, no long-lived key anywhere):

| | Repository | Workflow | Signs when |
|---|---|---|---|
| 1 | `PILOTAAI/unrent` | `.github/workflows/agent-release.yml` @ `refs/tags/agent-v<version>` | it built the release |
| 2 | **this repository** | `.github/workflows/rebuild.yml` @ `refs/tags/agent-v<version>` | it rebuilt the same tag **byte for byte** |

The agent checks both certificates (subject = the workflow at the tag, issuer GitHub Actions, source repository,
ref, owner id, GitHub-hosted runner), both Rekor inclusion proofs and an SCT each, offline, against the Sigstore
public-good trusted root compiled into it. One compromised pipeline cannot ship an agent alone.

## How it works

1. `watch.yml` (every 15 minutes) lists `agent-v*` tags of PILOTAAI/unrent (read-only deploy key) and, for a release
   that get.unrent.dev publishes with only the first signature (`"sigstore": "1-of-2"`):
   - first dispatches `rebuild-check.yml` on `main`: the same checkout, signature-1 check and byte-for-byte rebuild as
     `rebuild.yml`, with no token, tag, signature or release;
   - only once that dry run passed for the version at the same commit of `main`, its `tag` job creates the same tag
     on that commit with the release tagger GitHub App, whose push runs `rebuild.yml` at it. Only that App can create
     `agent-v*` tags here (PILOTAAI/unrent `infra/github/release-tags.tf`), and `rebuild.yml` refuses a tag that is not
     on this repository's `main`. The tag can never move or be deleted (ruleset), so a workflow that
     cannot run must not be tagged: agent-v0.4.1 was tagged on such a commit (the script lacked its executable bit
     through the sync) and stays at one signature; 0.5.2 is the first release through the dry run (2026-11-21: rebuilt byte for byte
     and countersigned; `agent-v0.5.0` and `agent-v0.5.1` were tagged but never released, see docs/release-signing.md). A tag whose
     `rebuild.yml` failed 3 times is no longer retried (the workflow at a tag never changes); a person can still
     dispatch it.
2. `rebuild.yml` (environment `rebuild`, tags `agent-v*` only):
   - checks signature 1 with cosign v3.1.4 and with the agent's own verifier;
   - `scripts/rebuild.sh`: the tag must be on PILOTAAI/unrent's `main`; downloads the published tarballs; takes the
     image lock from them but trusts none of it: resolves every image tag of the tag's source itself (the tag's
     `release-tool pin-images`) and requires the identical lock, and requires every `ghcr.io/pilotaai/*` digest to be
     attested by its own workflow on PILOTAAI/unrent `main`; rebuilds with the tag's own `agent/packaging/release.sh` (Go toolchain from `go.mod`,
     `-trimpath`, `-buildvcs=false`, `SOURCE_DATE_EPOCH` = commit time, deterministic archive); every tarball must
     have exactly the published SHA-256;
   - only then `cosign sign-blob` keylessly (signing config `signing-config.json`: Fulcio, Rekor v1 at
     rekor.sigstore.dev, the Sigstore TSA) and publishes `<tarball>.rebuild.sigstore.json` as this repository's
     release `agent-v<version>`.
3. Unrent's `deploy.yml` (started by its hourly `release-watch.yml`) copies the bundles to get.unrent.dev, verifies
   both with the agent's code, and marks the release `"sigstore": "2-of-2"`. Servers can now update.

A mismatch fails the run and shows which files differ; nothing is signed and no server updates.

## Enterprise release bundles

The same second signature covers the bundle an Enterprise install in a customer's own Cloudflare account runs
(`unrent-enterprise-<version>.tar`, PILOTAAI/unrent docs/enterprise-own-account.md §3):

| | Repository | Workflow | Signs when |
|---|---|---|---|
| 1 | `PILOTAAI/unrent` | `.github/workflows/enterprise-release.yml` @ `refs/heads/main` | it built the bundle from main's head |
| 2 | **this repository** | `.github/workflows/enterprise-rebuild.yml` @ `refs/tags/enterprise-v<version>` | it rebuilt the manifest's commit **byte for byte** |

1. `watch.yml` lists PILOTAAI/unrent's `enterprise-v*` tags. For a bundle whose record on get.unrent.dev
   (`/enterprise/records/<version>.json`) says `"sigstore": "1-of-2"`, it first runs `enterprise-rebuild-check.yml` on
   `main` (the dry run). Once that passed at the same commit, its `tag` job creates `enterprise-v<version>` here with the
   release tagger App. Only that App can create such a tag, and none can ever move or be deleted (ruleset).
2. `enterprise-rebuild.yml` (environment `enterprise-rebuild`, tags `enterprise-v*` only) checks its tag is on this
   repository's `main`. Then `scripts/enterprise-rebuild.sh`:
   - reads the record: the bundle's SHA-256, signature 1, the manifest and the console's attestation (PILOTAAI/unrent is
     internal; the bundle itself is never public);
   - checks out PILOTAAI/unrent at the manifest's commit, which must be on its main;
   - rebuilds with that commit's own `scripts/enterprise-release-build.sh`, every input from the manifest. The agent
     releases come from get.unrent.dev, 2-of-2 by the agent's verifier. The release it follows is this repository's own
     release of it: the manifest it rebuilt and countersigned;
   - checks the console's attestation over the rebuilt console (enterprise-release.yml on main at that commit);
   - requires the rebuilt manifest and the bundle's SHA-256 to be the record's;
   - verifies signature 1 over the rebuilt bytes with the installer's own verifier.

   Then the workflow checks signature 1 with cosign and signs keylessly. It checks both signatures with the installer
   and publishes `<bundle>.rebuild.sigstore.json`, `manifest.json` and `SHA256SUMS` as this repository's release
   `enterprise-v<version>`, never the bundle.
3. Unrent's `release-watch.yml` sees the release and runs `deploy.yml`, which verifies the bundle 2-of-2 with the
   installer. get.unrent.dev then serves it at `/enterprise/<version>/`, only with a download token.

Installs (`unrent-enterprise`) pin this workflow at the version's tag by this repository's id and owner id, as agents
pin `rebuild.yml`.

## What this protects against, and what not

It catches a release whose bytes, or whose pinned image digests, do not come from the tagged source on main: a compromised release run, runner,
action, cache or release token, or a tag on an unreviewed commit. It does not catch malicious source merged to
PILOTAAI/unrent's main (both workflows build it faithfully), and both repositories are managed by Unrent's OpenTofu
(`infra/github` in PILOTAAI/unrent): the GitHub token of that pipeline and GitHub itself remain trusted.
Every signature is public in Rekor; Unrent's `release-watch.yml` alerts and halts releases if either identity ever
signs something that is not a published release.

## Repository settings

Created and kept in shape by OpenTofu in PILOTAAI/unrent (`infra/github`, docs/release-signing.md): public, this
content on `main`, environment `rebuild` limited to `agent-v*` tags and `enterprise-rebuild` to `enterprise-v*` tags,
tag rulesets (`agent-v*` and `enterprise-v*` tags cannot be moved or deleted, and only the release tagger App can create
them), branch ruleset on `main`, and the Actions secret `UNRENT_SOURCE_DEPLOY_KEY` (the private half of a
read-only deploy key on PILOTAAI/unrent). Change these files in PILOTAAI/unrent (`release-rebuild/`), not here.
