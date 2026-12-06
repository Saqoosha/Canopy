# Sourced after ROOT_DIR is set. A jj workspace other than the default one has no
# .git, so git and gh cannot find the repo from ROOT_DIR. GIT_WORKDIR is a checkout
# where git can: ROOT_DIR itself, or the colocated checkout behind the workspace
# (they share one store, so refs and tags are the same). GH_REPO pins gh to it.
if [[ "$(git -C "$ROOT_DIR" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$ROOT_DIR" && pwd -P)" ]]; then
  GIT_WORKDIR="$ROOT_DIR"
else
  _jj_git_dir="$(jj -R "$ROOT_DIR" git root)" \
    || { echo "error: $ROOT_DIR is not the top of a git checkout, and jj git root failed there" >&2; exit 1; }
  GIT_WORKDIR="$(dirname "$_jj_git_dir")"
  [[ "$(git -C "$GIT_WORKDIR" rev-parse --absolute-git-dir 2>/dev/null)" == "$_jj_git_dir" ]] \
    || { echo "error: jj's git store $_jj_git_dir has no colocated checkout" >&2; exit 1; }
  unset _jj_git_dir
fi
GH_REPO="$(cd "$GIT_WORKDIR" && env -u GH_REPO gh repo view --json nameWithOwner --jq .nameWithOwner)"
export GH_REPO
