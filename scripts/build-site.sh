#!/usr/bin/env bash
#
# build-site.sh — assemble one site from its content repo + this infrastructure,
# then build it. This is the script Cloudflare runs inside its throwaway build.
#
#   build-site.sh <site> <content-root>
#
#     <site>          folder name under sites/ (e.g. shifted-knowledge)
#     <content-root>  path to the checked-out content repo (Cloudflare: "$PWD")
#
# It writes ONLY into sites/<site>/src/content and, for a site that accepts
# downloads, sites/<site>/public/downloads. It never touches app source.
# On any failure it exits non-zero and publishes nothing, so the last good
# deployment of the site stays live.
#
set -euo pipefail

SITE="${1:-}"
CONTENT_ROOT="${2:-}"

if [ -z "$SITE" ] || [ -z "$CONTENT_ROOT" ]; then
  echo "usage: build-site.sh <site> <content-root>" >&2
  exit 2
fi

# Resolve this script's location so the command works from any CWD.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONTENT_ROOT="$(cd "$CONTENT_ROOT" && pwd)"

# 1. Allowlist the site. Never trust an arbitrary name to index into the tree.
#    DOWNLOADS: whether the site's content contract has a downloads/ folder.
case "$SITE" in
  shifted-knowledge) DOWNLOADS=yes ;;
  moment-hill)       DOWNLOADS=no ;;
  *) echo "build-site: unknown site '$SITE'" >&2; exit 1 ;;
esac

APP="$INFRA_ROOT/sites/$SITE"
[ -d "$APP" ] || { echo "build-site: no app at $APP" >&2; exit 1; }

# 2. Enforce the content contract: the content repo must target the schema
#    version this app was built for.
EXPECTED="$(tr -d '[:space:]' < "$APP/CONTENT_SCHEMA")"
CONTRACT="$CONTENT_ROOT/content-contract.yml"
[ -f "$CONTRACT" ] || { echo "build-site: content repo has no content-contract.yml" >&2; exit 1; }
ACTUAL_SITE="$(awk -F: '/^site:/ {gsub(/[[:space:]]/,"",$2); print $2}' "$CONTRACT")"
ACTUAL="$(awk -F: '/^schema:/ {gsub(/[[:space:]]/,"",$2); print $2}' "$CONTRACT")"

if [ "$ACTUAL_SITE" != "$SITE" ]; then
  echo "build-site: content contract is for '$ACTUAL_SITE', not '$SITE'." >&2
  exit 1
fi

if [ "$ACTUAL" != "$EXPECTED" ]; then
  echo "build-site: content schema $ACTUAL is incompatible with $SITE infrastructure schema $EXPECTED." >&2
  echo "            Migrate the content (or pin an infrastructure version expecting schema $ACTUAL) before deploying." >&2
  exit 1
fi

# 3. Assemble content. Only src/content is ever written. Copy every collection
#    directory the content repo provides (posts, pages, and any site-specific
#    ones such as moment-hill's frameworks), so the platform stays site-agnostic.
CONTENT_DIR="$CONTENT_ROOT/content"
[ -d "$CONTENT_DIR" ] || { echo "build-site: content repo has no content/ directory" >&2; exit 1; }

# Git can store symlinks. Following one here would let a content checkout read
# outside content/ during the build, so reject the checkout before touching the
# app. The content contract is markdown and images made of regular files.
if find "$CONTENT_DIR" -type l -print -quit | grep -q .; then
  echo "build-site: symlinks are not allowed anywhere under content/" >&2
  exit 1
fi

DEST="$APP/src/content"
# If a developer ran dev-link.sh, src/content is a symlink into the content repo.
# Remove the LINK (not its target) before wiping, so we never rm -rf through it
# into the real content. Cloudflare's fresh checkout never has this link.
[ -L "$DEST" ] && rm -f "$DEST"
rm -rf "$DEST"
mkdir -p "$DEST"

shopt -s nullglob
for dir in "$CONTENT_DIR"/*/; do
  name="$(basename "$dir")"
  # downloads/ is not a collection: it is published as files, below.
  [ "$name" = "downloads" ] && continue
  cp -R "$dir" "$DEST/$name"
done
shopt -u nullglob

# 3b. Downloads. content/downloads/ holds files offered for download as they are,
#     served at /downloads/<name>. Fail closed: only a site whose contract has
#     the folder may carry one, and only flat, lowercase, hyphenated PDFs. Anything
#     else (a page, a script, a subfolder) would be served from the site's origin.
DL_SRC="$CONTENT_DIR/downloads"
DL_DEST="$APP/public/downloads"
[ -L "$DL_DEST" ] && rm -f "$DL_DEST"
rm -rf "$DL_DEST"
if [ -e "$DL_SRC" ]; then
  if [ "$DOWNLOADS" != yes ]; then
    echo "build-site: $SITE's content contract has no downloads/ folder" >&2
    exit 1
  fi
  [ -d "$DL_SRC" ] || { echo "build-site: content/downloads is not a directory" >&2; exit 1; }
  bad="$(find "$DL_SRC" -mindepth 1 ! -name '.DS_Store' \( ! -type f -o -path "$DL_SRC/*/*" \) -print -quit)"
  if [ -z "$bad" ]; then
    for f in "$DL_SRC"/* "$DL_SRC"/.[!.]* "$DL_SRC"/..?*; do
      [ -e "$f" ] || continue
      name="$(basename "$f")"
      [ "$name" = ".DS_Store" ] && continue
      case "$name" in
        *[!a-z0-9.-]* | -* | .*) bad="$f"; break ;;
        *.pdf) ;;
        *) bad="$f"; break ;;
      esac
    done
  fi
  if [ -n "$bad" ]; then
    echo "build-site: not allowed in content/downloads: ${bad#$CONTENT_ROOT/}" >&2
    echo "            Only flat, lowercase, hyphenated .pdf files." >&2
    exit 1
  fi
  mkdir -p "$DL_DEST"
  find "$DL_SRC" -mindepth 1 -type f -name '*.pdf' -exec cp {} "$DL_DEST/" \;
fi

# 4. Build the app through its npm script, not a bare astro build: the script is
#    the site's own contract and may do more than astro build.
cd "$APP"
npm ci
npm run build

# 5. Confirm output before declaring success.
if [ ! -d "$APP/dist" ] || [ -z "$(ls -A "$APP/dist" 2>/dev/null)" ]; then
  echo "build-site: build produced no dist/ output" >&2
  exit 1
fi

echo "build-site: $SITE built successfully -> sites/$SITE/dist"
