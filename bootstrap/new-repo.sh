#!/usr/bin/env bash
# new-repo.sh — create/wire an oxiverse-ecosystem repo to GitLab and Twigpine.
#
# Usage: new-repo.sh <repo-name> [public|private]
#
# - Creates the GitHub repo (if absent) with the given visibility.
# - Creates the matching GitLab project in group 150645583 (if absent).
# - Adds the shared GitLab deploy key (can_push) to that project.
# - Generates/reuses a per-repo read-only GitHub deploy key, sets the secrets
#   the reusable workflow needs, writes the caller workflow, and pushes.
# - Public repos also get a Twigpine repo on the first run; private repos skip it.
#
# Requires: gh (authenticated), glab (authenticated), git, ssh-keygen.
set -euo pipefail

ORG="oxiverse-ecosystem"
GROUP_ID="150645583"
GROUP_PATH="oxiverse"
GITLAB_KEY="$HOME/.ssh/github-actions-mirror"
GITLAB_KEY_PUB="$HOME/.ssh/github-actions-mirror.pub"
TWIGPINE_IDENTITY="$HOME/.twigpine/identity.pem"
TWIGPINE_UCAN="$HOME/.twigpine/ucan.json"
KEY_DIR="$HOME/.ssh/mirror-keys"
WORKFLOW=".github/workflows/mirror-to-gitlab.yml"

NAME="${1:-}"
VIS="${2:-public}"
if [[ -z "$NAME" ]]; then
  echo "usage: $0 <repo-name> [public|private]" >&2
  exit 2
fi
if [[ ! "$VIS" =~ ^(public|private)$ ]]; then
  echo "visibility must be 'public' or 'private'" >&2
  exit 2
fi
if [[ ! "$NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "invalid repository name: $NAME" >&2
  exit 2
fi

REPO="$ORG/$NAME"
TWIGPINE=true
[[ "$VIS" == "private" ]] && TWIGPINE=false

for bin in gh glab git ssh-keygen; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done
for f in "$GITLAB_KEY" "$GITLAB_KEY_PUB" "$TWIGPINE_IDENTITY" "$TWIGPINE_UCAN"; do
  [[ -f "$f" ]] || { echo "missing key file: $f" >&2; exit 1; }
done

if [[ "${TMPDIR:-}" =~ ^[A-Za-z]: ]]; then
  BASE="$TMPDIR"
else
  BASE="$HOME/.cache"
fi
mkdir -p "$BASE"
TMP="$(mktemp -d "$BASE/new-repo.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

step() { printf '\n== %s\n' "$*"; }
ok()   { printf '   %s\n' "$*"; }

step "GitHub repo"
if gh repo view "$REPO" >/dev/null 2>&1; then
  ok "exists: $REPO"
else
  gh repo create "$REPO" --"$VIS" >/dev/null
  ok "created: $REPO ($VIS)"
fi

mkdir -p "$TMP/repo"
cd "$TMP/repo"
git init -q
git remote add origin "https://github.com/$REPO.git"
git config credential.helper '!f() { gh auth git-credential "$@"; }; f'
if git ls-remote --exit-code --heads origin >/dev/null 2>&1; then
  BRANCH="$(git ls-remote --symref origin HEAD | awk '/ref:/{sub("refs/heads/", "", $2); print $2; exit}')"
  git fetch -q origin
  git checkout -q -B "$BRANCH" "origin/$BRANCH"
else
  git symbolic-ref HEAD refs/heads/main
  BRANCH="main"
fi

step "GitLab project"
if glab api "projects/$GROUP_PATH%2F$NAME" >/dev/null 2>&1; then
  GL_ID="$(glab api "projects/$GROUP_PATH%2F$NAME" --jq .id)"
  ok "exists: project $GL_ID"
else
  GL_ID="$(glab api --method POST projects \
    -f namespace_id="$GROUP_ID" \
    -f name="$NAME" \
    -f visibility="$VIS" \
    --jq .id)"
  ok "created: project $GL_ID ($VIS)"
fi

step "GitLab deploy key"
KEY_STATE="$(glab api "projects/$GL_ID/deploy_keys" \
  --jq '.[] | select(.title=="github-actions-mirror-v2") | "\(.id) \(.can_push)"' | head -1 || true)"
if [[ -z "$KEY_STATE" ]]; then
  glab api --method POST "projects/$GL_ID/deploy_keys" \
    -f title='github-actions-mirror-v2' \
    -f key="$(cat "$GITLAB_KEY_PUB")" \
    -f can_push=true >/dev/null
  ok "added deploy key (can_push)"
elif [[ "$KEY_STATE" != *" true" ]]; then
  KID="${KEY_STATE%% *}"
  glab api --method DELETE "projects/$GL_ID/deploy_keys/$KID" >/dev/null
  glab api --method POST "projects/$GL_ID/deploy_keys" \
    -f title='github-actions-mirror-v2' \
    -f key="$(cat "$GITLAB_KEY_PUB")" \
    -f can_push=true >/dev/null
  ok "re-added deploy key (was can_push=false)"
else
  ok "deploy key already present and can_push"
fi

step "GitHub deploy key + secrets"
if gh secret list --repo "$REPO" | cut -f1 | tr -d '\r' | grep -qx 'GH_SSH_KEY' && [[ -f "$KEY_DIR/$NAME" ]]; then
  ok "reusing existing GH_SSH_KEY"
else
  mkdir -p "$KEY_DIR"
  if [[ ! -f "$KEY_DIR/$NAME" ]]; then
    ssh-keygen -t ed25519 -N '' -C "github-mirror-read-$NAME" -f "$KEY_DIR/$NAME" >/dev/null
  fi
  for KID in $(gh api "repos/$REPO/keys" \
      --jq ".[] | select(.title==\"github-mirror-read-$NAME\") | .id"); do
    gh api --method DELETE "repos/$REPO/keys/$KID" >/dev/null
  done
  gh api --method POST "repos/$REPO/keys" \
    -f title="github-mirror-read-$NAME" \
    -f key="$(cat "$KEY_DIR/$NAME.pub")" \
    -F read_only=true >/dev/null
  gh secret set GH_SSH_KEY --repo "$REPO" < "$KEY_DIR/$NAME" >/dev/null
  ok "wired new read-only GitHub deploy key"
fi

gh secret set GITLAB_MIRROR_SSH_KEY --repo "$REPO" < "$GITLAB_KEY" >/dev/null
gh secret set TWIGPINE_IDENTITY --repo "$REPO" < "$TWIGPINE_IDENTITY" >/dev/null
gh secret set TWIGPINE_UCAN --repo "$REPO" < "$TWIGPINE_UCAN" >/dev/null
ok "set GITLAB_MIRROR_SSH_KEY, TWIGPINE_IDENTITY, TWIGPINE_UCAN"

step "Workflow"
mkdir -p .github/workflows
cat > "$WORKFLOW" <<'YAML'
name: mirror-to-gitlab

on:
  push:
  delete:
  workflow_dispatch:

concurrency:
  group: mirror-gitlab
  cancel-in-progress: false

jobs:
  mirror:
    uses: oxiverse-ecosystem/mirror-workflows/.github/workflows/mirror-to-gitlab.yml@main
    secrets: inherit
    with:
      repo_slug: ${{ github.repository }}
      repo_name: ${{ github.event.repository.name }}
YAML
if [[ "$TWIGPINE" == "false" ]]; then
  printf '      twigpine: false\n' >> "$WORKFLOW"
fi

if git diff --quiet -- "$WORKFLOW" && git ls-files --error-unmatch "$WORKFLOW" >/dev/null 2>&1; then
  ok "caller workflow already up to date"
else
  GH_LOGIN="$(gh api user --jq .login)"
  GH_EMAIL="$(gh api user --jq '.email // empty')"
  if [[ -z "$GH_EMAIL" ]]; then
    GH_ID="$(gh api user --jq .id)"
    GH_EMAIL="$GH_ID+$GH_LOGIN@users.noreply.github.com"
  fi
  git config user.name "$(gh api user --jq '.name // .login')"
  git config user.email "$GH_EMAIL"
  git add "$WORKFLOW"
  git commit -m "chore: wire mirror-to-gitlab" >/dev/null
  git -c 'credential.helper=!f() { gh auth git-credential "$@"; }; f' push -u origin "$BRANCH" >/dev/null
  ok "committed and pushed ($BRANCH)"
fi

step "Done"
echo "   GitHub:  https://github.com/$REPO"
echo "   GitLab:  https://gitlab.com/$GROUP_PATH/$NAME"
if [[ "$TWIGPINE" == "true" ]]; then
  echo "   Twigpine: created on this push (or updated)"
else
  echo "   Twigpine: skipped (private)"
fi
RUN_ID="$(gh run list --repo "$REPO" --limit 1 --json databaseId --jq '.[0].databaseId // empty')"
if [[ -n "$RUN_ID" ]]; then
  echo "   Run:     https://github.com/$REPO/actions/runs/$RUN_ID"
fi