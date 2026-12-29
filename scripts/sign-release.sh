#!/usr/bin/env bash
#
# Signs the plugin catalog of a draft release and publishes the release.
#
#   scripts/sign-release.sh vX.Y.Z
#
# Pushing a tag makes the Release workflow build a draft that nobody else can
# see. This script downloads the draft and the workflow's own catalog.json and
# SHA256SUMS, checks that they agree and that they cover every tarball, signs
# catalog.json with the release key on this computer, uploads catalog.json.sig,
# and publishes. Published releases are never changed.
#
# The key is TideMail's release key, ~/.ssh/tidemail-release or
# $TIDEMAIL_RELEASE_KEY. The signature has its own namespace, so it can't be
# passed off as a signature of a TideMail release. The public key must be listed
# in internal/update/release_signers of a TideMail checkout: ../tidemail, or
# $TIDEMAIL_SRC.
set -euo pipefail

REPO="allisonhere/tidemail-plugins"
NAMESPACE="tidemail-plugin-catalog"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIGNERS="${TIDEMAIL_SRC:-$ROOT/../tidemail}/internal/update/release_signers"
KEY="${TIDEMAIL_RELEASE_KEY:-$HOME/.ssh/tidemail-release}"

die() { echo "sign-release: $*" >&2; exit 1; }

TAG="${1:-}"
[[ $# -eq 1 && $TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "usage: scripts/sign-release.sh vX.Y.Z"
for tool in gh git jq ssh-keygen sha256sum; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
done
[ -f "$KEY" ] || die "no release key at $KEY"
[ -f "$SIGNERS" ] || die "no $SIGNERS; set TIDEMAIL_SRC to a TideMail checkout"

public=$(ssh-keygen -y -P '' -f "$KEY" 2>/dev/null || cat "$KEY.pub") || die "can't read the public half of $KEY"
public=$(printf '%s\n' "$public" | cut -d ' ' -f 1,2)
grep -qF -- "$public" "$SIGNERS" || die "$KEY is not listed in $SIGNERS"

immutable=$(gh api "repos/$REPO/immutable-releases" --jq .enabled) || die "could not check Immutable releases for $REPO"
[ "$immutable" = true ] || die "turn on Immutable releases for $REPO first"

commit=$(git -C "$ROOT" rev-parse --verify --quiet "$TAG^{commit}") || die "no tag $TAG in this checkout"
remote=$(gh api "repos/$REPO/commits/$TAG" --jq .sha) || die "GitHub has no tag $TAG"
[ "$commit" = "$remote" ] || die "$TAG is $commit here but $remote on GitHub"
run_id=$(gh run list --repo "$REPO" --workflow release.yml --commit "$commit" --branch "$TAG" --event push \
  --status success --json databaseId --jq '.[0].databaseId // empty') || die "could not read the workflow runs for $TAG"
[ -n "$run_id" ] || die "the Release workflow for $TAG has not finished"
draft=$(gh release view "$TAG" --repo "$REPO" --json isDraft --jq .isDraft) || die "there is no release $TAG yet"
[ "$draft" = true ] || die "release $TAG is already published; only a draft can be signed"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/draft" "$work/built"
gh release download "$TAG" --repo "$REPO" --dir "$work/draft"
gh run download "$run_id" --repo "$REPO" --name release-catalog --dir "$work/built"

# A signature left by an interrupted run is replaced below.
cd "$work/draft"
rm -f catalog.json.sig
for name in catalog.json SHA256SUMS; do
  cmp -s "$name" "$work/built/$name" || die "$name in the draft is not the one the workflow built"
done
sha256sum --check --strict --quiet SHA256SUMS || die "the tarballs do not match SHA256SUMS"

# The draft must hold exactly the listed tarballs, and every catalog entry that
# points at this release must name one of them with the same hash.
base="https://github.com/$REPO/releases/download/$TAG/"
sort SHA256SUMS >"$work/sums"
jq -r --arg base "$base" \
  '.plugins[].assets[] | select(.url | startswith($base)) | "\(.sha256)  \(.url[($base | length):])"' \
  catalog.json | sort >"$work/listed"
cmp -s "$work/sums" "$work/listed" || die "catalog.json and SHA256SUMS list different tarballs"
{ awk '{ print $2 }' SHA256SUMS; printf '%s\n' catalog.json SHA256SUMS; } | sort >"$work/expected"
find . -type f -printf '%P\n' | sort >"$work/present"
cmp -s "$work/expected" "$work/present" || die "the draft holds files that SHA256SUMS does not list"

echo "Signing the catalog of $TAG:"
jq -r '.plugins[] | "  \(.id) \(.version)"' catalog.json
# Entries hosted elsewhere were not downloaded, so show them before signing.
jq -r --arg base "$base" '.plugins[].assets[].url | select(startswith($base) | not) | "  not checked here: \(.)"' catalog.json

ssh-keygen -Y sign -f "$KEY" -n "$NAMESPACE" catalog.json
sed -n 's/^ssh-/tidemail ssh-/p' "$SIGNERS" >"$work/allowed"
ssh-keygen -Y verify -f "$work/allowed" -I tidemail -n "$NAMESPACE" -s catalog.json.sig <catalog.json ||
  die "the new signature does not verify"

gh release upload "$TAG" catalog.json.sig --repo "$REPO" --clobber
gh release edit "$TAG" --repo "$REPO" --draft=false --latest
echo "Signed and published $TAG."
