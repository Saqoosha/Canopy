# Sourced after ROOT_DIR is set. A jj workspace other than the default one has no
# .git, so git and gh cannot find the repo from ROOT_DIR. GIT_WORKDIR is a checkout
# where git can: ROOT_DIR itself, or the colocated checkout behind the workspace
# (they share one store, so refs and tags are the same). GH_REPO pins gh to it.
if git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  GIT_WORKDIR="$ROOT_DIR"
else
  GIT_WORKDIR="$(dirname "$(jj -R "$ROOT_DIR" git root)")"
  git -C "$GIT_WORKDIR" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "error: no git checkout for $ROOT_DIR (jj repo is not colocated?)" >&2; exit 1; }
fi
if [[ -z "${GH_REPO:-}" ]]; then
  GH_REPO="$(cd "$GIT_WORKDIR" && gh repo view --json nameWithOwner --jq .nameWithOwner)"
  export GH_REPO
fi
