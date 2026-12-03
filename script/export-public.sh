#!/usr/bin/env bash
# Builds a clean public copy of this repo with ONE commit under a neutral author, so the private history
# (and the email on its commits) never leaves this machine. Also builds a gh-pages branch holding only site/.
#   script/export-public.sh ~/code/tix-public
# Then, from that folder, push with the public account's own token (see LAUNCH.md).
set -euo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:?usage: script/export-public.sh <new-folder>}"
NAME="${PUBLIC_AUTHOR_NAME:-tix-dev}"
MAIL="${PUBLIC_AUTHOR_EMAIL:-tix-dev@users.noreply.github.com}"
[ ! -e "$DEST" ] || { echo "$DEST already exists; pick a new folder"; exit 1; }
[ -z "$(git -C "$SRC" status --porcelain)" ] || { echo "commit your changes first (git status is not clean)"; exit 1; }

git clone --quiet --no-hardlinks "$SRC" "$DEST"
cd "$DEST"
git config user.name "$NAME"
git config user.email "$MAIL"
git checkout --quiet --orphan public
git commit --quiet -m "TIX: TicketHook, FanPoints, buyback tokenomics, site"
git branch --quiet -D main
git branch --quiet -m main
git remote remove origin
git subtree split --quiet --prefix site -b gh-pages >/dev/null
git reflog expire --expire=now --all
git gc --quiet --prune=now
echo "public copy : $DEST"
echo "branches    : $(git branch --format='%(refname:short)' | tr '\n' ' ')"
echo "authors     : $(git log --all --format='%an <%ae>' | sort -u | tr '\n' ' ')"
echo "commits     : $(git rev-list --all --count)"
