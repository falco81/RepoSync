#!/bin/bash
source /opt/github-mirror/venv/bin/activate

# ============================================================
# Configuration – edit these values before first run
# ============================================================
GITHUB_USER="your-username"             # your GitHub username
GITHUB_TOKEN="ghp_xxxxxxxxxxxx"         # your Personal Access Token
SITE_URL="https://docs.example.com"     # public URL of your server
# ============================================================

REPOS_DIR="/opt/github-mirror/repos"
MKDOCS_DIR="/opt/github-mirror/mkdocs"
WWW_DIR="/var/www/html/docs"
ARCHIVE_DIR="/opt/github-mirror/archive"  # physical dir – Apache serves this as /rawfiles/
LOG="/var/log/github-mirror/sync.log"

# ---- Archive retention (applied to each repository separately) ----
KEEP_DAYS=30     # delete archives older than this many days
KEEP_MAX=10      # keep at most this many newest archives per repo (0 = no limit)
KEEP_MIN=1       # always keep this many newest archives, regardless of age

for V in KEEP_DAYS KEEP_MAX KEEP_MIN; do
  if [[ ! "${!V}" =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo "Invalid $V='${!V}' - must be a whole number. Nothing was changed." >&2
    exit 1
  fi
done

# ============================================================
# Functions
# ============================================================

# Create an archive via a temporary file, so that a failed tar (e.g. full disk)
# never leaves a broken .tar.gz behind.
create_archive() {
  local name="$1" out="$ARCHIVE_DIR/$1/$1_${TIMESTAMP}.tar.gz"
  if tar -czf "$out.part" --exclude='.git' -C "$REPOS_DIR" "$name" 2>> "$LOG"; then
    mv -f "$out.part" "$out"
  else
    rm -f "$out.part"
    echo "  ERROR: archive failed: $name" >> "$LOG"
    return 1
  fi
}

# Delete archives according to KEEP_DAYS / KEEP_MAX / KEEP_MIN.
# With "dry" as the first argument it only prints what would be deleted.
apply_retention() {
  local mode="$1" now dir file i age size reason count=0 bytes=0
  now=$(date +%s)
  [ "$mode" = "dry" ] || find "$ARCHIVE_DIR" -name "*.tar.gz.part" -delete

  for dir in "$ARCHIVE_DIR"/*/; do
    [ -d "$dir" ] || continue
    i=0
    # The timestamp is part of the file name, so reverse sort = newest first
    while IFS= read -r file; do
      i=$((i + 1))
      [ "$i" -le "$KEEP_MIN" ] && continue
      age=$(( (now - $(stat -c %Y "$file")) / 86400 ))
      if [ "$KEEP_MAX" -gt 0 ] && [ "$i" -gt "$KEEP_MAX" ]; then
        reason="over $KEEP_MAX archives"
      elif [ "$age" -gt "$KEEP_DAYS" ]; then
        reason="$age days old"
      else
        continue
      fi
      size=$(stat -c %s "$file")
      if [ "$mode" = "dry" ]; then
        echo "  would delete: $(basename "$file") ($(numfmt --to=iec "$size"), $reason)"
      else
        rm -f "$file" || continue
        echo "  Deleted: $(basename "$file") ($reason)" >> "$LOG"
      fi
      count=$((count + 1)); bytes=$((bytes + size))
    done < <(find "$dir" -maxdepth 1 -type f -name "*.tar.gz" | sort -r)
  done
  RETENTION_RESULT="$count archives, $(numfmt --to=iec "$bytes")"
}

# Generated MkDocs files are only needed during the build
remove_build_files() {
  rm -rf "${MKDOCS_DIR:?}/docs" "${MKDOCS_DIR:?}/site"
}

# ============================================================
# Preview – show what retention would delete, change nothing
# Usage: ./sync-github.sh --cleanup --dry-run
# ============================================================
if [[ "$1" == "--cleanup" && "$2" == "--dry-run" ]]; then
  echo "KEEP_DAYS=$KEEP_DAYS KEEP_MAX=$KEEP_MAX KEEP_MIN=$KEEP_MIN"
  apply_retention dry
  echo "Would delete: $RETENTION_RESULT. Nothing was changed."
  echo "MkDocs build files that would also be removed:"
  du -shc "$MKDOCS_DIR/docs" "$MKDOCS_DIR/site" 2>/dev/null
  exit 0
elif [[ -n "$1" && "$1" != "--resync-archives" ]] && [[ "$1" != "--cleanup" || -n "$2" ]]; then
  echo "Usage: $0 [--resync-archives | --cleanup [--dry-run]]" >&2
  exit 1
fi

# Never let two runs (e.g. cron + manual) work on the same files
exec 9> /opt/github-mirror/.sync.lock
if ! flock -n 9; then
  echo "Another run is in progress, exiting." | tee -a "$LOG" >&2
  exit 1
fi

# ============================================================
# Cleanup mode – free disk space now, without syncing
# Usage: ./sync-github.sh --cleanup
# ============================================================
if [[ "$1" == "--cleanup" ]]; then
  echo "CLEANUP: $(date '+%Y-%m-%d %H:%M')" >> "$LOG"
  apply_retention
  remove_build_files
  echo "Deleted: $RETENTION_RESULT, plus MkDocs build files." | tee -a "$LOG"
  exit 0
fi

echo "==============================" >> "$LOG"
echo "START: $(date '+%Y-%m-%d %H:%M')" >> "$LOG"

mkdir -p "$REPOS_DIR" "$MKDOCS_DIR/docs" "$ARCHIVE_DIR"

# ============================================================
# Resync mode – rebuild missing archives for all repositories
# Usage: ./sync-github.sh --resync-archives
# ============================================================
if [[ "$1" == "--resync-archives" ]]; then
  echo "==============================" >> "$LOG"
  echo "RESYNC START: $(date '+%Y-%m-%d %H:%M')" >> "$LOG"
  echo "Running archive resync..." >> "$LOG"
  TIMESTAMP=$(date '+%Y%m%d_%H%M')
  RESYNC_COUNT=0
  REMOVED_COUNT=0

  for REPO_PATH in "$REPOS_DIR"/*/; do
    REPO_NAME=$(basename "$REPO_PATH")
    REPO_ARCHIVE_DIR="$ARCHIVE_DIR/$REPO_NAME"
    mkdir -p "$REPO_ARCHIVE_DIR"

    # Remove corrupt/empty archives (failed tar creates empty files)
    for ARCH in "$REPO_ARCHIVE_DIR"/*.tar.gz; do
      [ -f "$ARCH" ] || continue
      if ! tar -tzf "$ARCH" &>/dev/null; then
        echo "  Removing corrupt archive: $(basename \"$ARCH\")" >> "$LOG"
        rm -f "$ARCH"
        ((REMOVED_COUNT++))
      fi
    done

    # Count remaining valid archives
    VALID=$(find "$REPO_ARCHIVE_DIR" -name "*.tar.gz" 2>/dev/null | wc -l)

    if [ "$VALID" -eq 0 ]; then
      echo "  Rebuilding archive: $REPO_NAME" >> "$LOG"
      create_archive "$REPO_NAME" && ((RESYNC_COUNT++))
    else
      echo "  OK (skipping): $REPO_NAME ($VALID valid archive(s) exist)" >> "$LOG"
    fi
  done

  echo "Resync complete: removed $REMOVED_COUNT corrupt, rebuilt $RESYNC_COUNT archives" >> "$LOG"
  echo "RESYNC DONE: $(date '+%Y-%m-%d %H:%M')" >> "$LOG"
  echo ""
  echo "Done. Removed $REMOVED_COUNT corrupt archives, rebuilt $RESYNC_COUNT."
  echo "Run the script without arguments to do a full sync."
  deactivate
  exit 0
fi

# ---- 1. Fetch list of all repositories (paginated) ----
echo "Fetching repository list..." >> "$LOG"
PAGE=1
REPOS=""
while true; do
  BATCH=$(curl -s -H "Authorization: token $GITHUB_TOKEN" \
    "https://api.github.com/user/repos?per_page=100&type=all&page=$PAGE" \
    | python3 -c "
import sys, json
data = json.load(sys.stdin)
if not data: exit()
for r in data: print(r['clone_url'])
")
  [ -z "$BATCH" ] && break
  REPOS="$REPOS $BATCH"
  ((PAGE++))
done

# ---- 2. Clone or pull + archive on change ----
TIMESTAMP=$(date '+%Y%m%d_%H%M')

for REPO_URL in $REPOS; do
  AUTH_URL=$(echo "$REPO_URL" | sed "s|https://|https://$GITHUB_TOKEN@|")
  REPO_NAME=$(basename "$REPO_URL" .git)
  REPO_PATH="$REPOS_DIR/$REPO_NAME"
  REPO_ARCHIVE_DIR="$ARCHIVE_DIR/$REPO_NAME"
  mkdir -p "$REPO_ARCHIVE_DIR"

  if [ -d "$REPO_PATH/.git" ]; then
    OLD_HASH=$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null)
    echo "Pull: $REPO_NAME" >> "$LOG"
    git -C "$REPO_PATH" pull --quiet 2>> "$LOG"
    NEW_HASH=$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null)

    if [ "$OLD_HASH" != "$NEW_HASH" ]; then
      echo "  Archiving changes: $REPO_NAME ($TIMESTAMP)" >> "$LOG"
      create_archive "$REPO_NAME"
    else
      echo "  No changes: $REPO_NAME" >> "$LOG"
    fi
  else
    echo "Clone: $REPO_NAME" >> "$LOG"
    git clone --quiet "$AUTH_URL" "$REPO_PATH" 2>> "$LOG"
    echo "  Initial archive: $REPO_NAME ($TIMESTAMP)" >> "$LOG"
    create_archive "$REPO_NAME"
  fi
done

# ---- 3. Apply archive retention ----
echo "Retention (days=$KEEP_DAYS max=$KEEP_MAX min=$KEEP_MIN)..." >> "$LOG"
apply_retention
echo "  Deleted: $RETENTION_RESULT" >> "$LOG"
TOTAL_FILES=$(find "$ARCHIVE_DIR" -name "*.tar.gz" | wc -l)
echo "  Remaining archives: $TOTAL_FILES" >> "$LOG"

# ---- 4. Clean old docs – delete everything, regenerate from scratch ----
rm -rf "$MKDOCS_DIR/docs"
mkdir -p "$MKDOCS_DIR/docs"

# ---- 5. Main index page ----
cat > "$MKDOCS_DIR/docs/index.md" << EOF
# GitHub Mirror – $GITHUB_USER

Local backup of all repositories from [github.com/$GITHUB_USER](https://github.com/$GITHUB_USER).

**Last updated:** $(date '+%Y-%m-%d %H:%M')

---

## Projects

EOF

# ---- 6. MkDocs configuration ----
# Navigation:
#   Top bar:  Home | Projects | Archives
#   Sidebar:  all repositories listed under Projects section
cat > "$MKDOCS_DIR/mkdocs.yml" << EOF
site_name: GitHub Mirror – $GITHUB_USER
site_description: Local backup of GitHub repositories
site_url: $SITE_URL

theme:
  name: material
  language: en
  palette:
    scheme: slate
    primary: indigo
    accent: indigo
  features:
    - navigation.tabs           # top-level sections become tabs
    - navigation.tabs.sticky    # tabs stay visible while scrolling
    - navigation.sections       # sidebar shows sections expanded
    - navigation.indexes        # section index pages
    - navigation.top            # back-to-top button
    - navigation.expand         # expand sidebar by default
    - search.highlight
    - search.suggest
    - content.code.copy

docs_dir: docs

nav:
  - Home: index.md
  - Projects:
EOF

# ---- 7. Archive overview page ----
ARCHIVE_INDEX="$MKDOCS_DIR/docs/archives.md"
MAX_TEXT=""
[ "$KEEP_MAX" -gt 0 ] && MAX_TEXT=", at most **$KEEP_MAX** per repository"
cat > "$ARCHIVE_INDEX" << EOF
# 🗄️ Repository Archives

Snapshots of all repositories – retained for **$KEEP_DAYS days**$MAX_TEXT.
The newest $KEEP_MIN per repository are always kept.
A new archive is created **only when changes are detected**.

<a href="$SITE_URL/rawfiles/" target="_blank" style="background:#1976D2;color:white;padding:8px 16px;text-decoration:none;border-radius:5px;font-weight:bold;">📂 Open raw file browser</a>

**Last updated:** $(date '+%Y-%m-%d %H:%M')

---

EOF

for REPO_ARCHIVE_DIR in "$ARCHIVE_DIR"/*/; do
  REPO_NAME=$(basename "$REPO_ARCHIVE_DIR")
  ARCHIVE_COUNT=$(find "$REPO_ARCHIVE_DIR" -name "*.tar.gz" 2>/dev/null | wc -l)

  [ "$ARCHIVE_COUNT" -eq 0 ] && continue

  echo "## 📦 $REPO_NAME" >> "$ARCHIVE_INDEX"
  echo "" >> "$ARCHIVE_INDEX"
  echo "| File | Date | Size | Download |" >> "$ARCHIVE_INDEX"
  echo "|------|------|------|----------|" >> "$ARCHIVE_INDEX"

  find "$REPO_ARCHIVE_DIR" -name "*.tar.gz" | sort -r | while read -r ARCH; do
    ARCH_NAME=$(basename "$ARCH")
    ARCH_DATE=$(echo "$ARCH_NAME" | grep -oP '\d{8}_\d{4}' | \
      sed 's/\(....\)\(..\)\(..\)_\(..\)\(..\)/\3.\2.\1 \4:\5/')
    ARCH_SIZE=$(du -sh "$ARCH" | cut -f1)
    ARCH_URL="$SITE_URL/rawfiles/$REPO_NAME/$ARCH_NAME"
    echo "| $ARCH_NAME | $ARCH_DATE | $ARCH_SIZE | [⬇️ Download]($ARCH_URL) |" >> "$ARCHIVE_INDEX"
  done

  echo "" >> "$ARCHIVE_INDEX"
done

# ---- 8. Copy ALL repository files and generate project pages ----
echo "Processing repositories..." >> "$LOG"
for REPO_PATH in "$REPOS_DIR"/*/; do
  REPO_NAME=$(basename "$REPO_PATH")
  FILE_COUNT=$(find "$REPO_PATH" -not -path '*/.git/*' -type f 2>/dev/null | wc -l)

  [ "$FILE_COUNT" -eq 0 ] && continue

  echo "  → $REPO_NAME ($FILE_COUNT files)" >> "$LOG"

  DEST="$MKDOCS_DIR/docs/$REPO_NAME"
  mkdir -p "$DEST"

  rsync -a --exclude='.git/' "$REPO_PATH" "$DEST/"

  if [ -f "$DEST/README.md" ]; then
    cp "$DEST/README.md" "$DEST/index.md"
  else
    echo "# $REPO_NAME" > "$DEST/index.md"
  fi

  # ZIP download button
  cat >> "$DEST/index.md" << MDEOF

<div style="margin: 1em 0;">
<a href="$SITE_URL/cgi-bin/download-repo.cgi?repo=$REPO_NAME"
   style="background:#4CAF50;color:white;padding:10px 20px;text-decoration:none;border-radius:5px;font-weight:bold;">
  📦 Download entire project as ZIP
</a>
</div>

---

## 📁 Files

MDEOF

  find "$DEST" -not -path '*/.git/*' -not -name '*.md' -type f | sort | while read -r FILE; do
    REL="${FILE#$DEST/}"
    echo "- [📄 $REL]($REL)" >> "$DEST/index.md"
  done

  # Last 5 archive versions
  REPO_ARCHIVE_DIR="$ARCHIVE_DIR/$REPO_NAME"
  ARCHIVE_COUNT=$(find "$REPO_ARCHIVE_DIR" -name "*.tar.gz" 2>/dev/null | wc -l)

  if [ "$ARCHIVE_COUNT" -gt 0 ]; then
    cat >> "$DEST/index.md" << MDEOF

---

## 🗄️ Archive Versions

Available snapshots: **$ARCHIVE_COUNT** → [View all](../archives.md)

| File | Date | Size | Download |
|------|------|------|----------|
MDEOF

    find "$REPO_ARCHIVE_DIR" -name "*.tar.gz" | sort -r | head -5 | while read -r ARCH; do
      ARCH_NAME=$(basename "$ARCH")
      ARCH_DATE=$(echo "$ARCH_NAME" | grep -oP '\d{8}_\d{4}' | \
        sed 's/\(....\)\(..\)\(..\)_\(..\)\(..\)/\3.\2.\1 \4:\5/')
      ARCH_SIZE=$(du -sh "$ARCH" | cut -f1)
      ARCH_URL="$SITE_URL/rawfiles/$REPO_NAME/$ARCH_NAME"
      echo "| $ARCH_NAME | $ARCH_DATE | $ARCH_SIZE | [⬇️ Download]($ARCH_URL) |" >> "$DEST/index.md"
    done
    echo "" >> "$DEST/index.md"
  fi

  # Add to nav under Projects section (indented under "Projects:")
  echo "      - $REPO_NAME: $REPO_NAME/index.md" >> "$MKDOCS_DIR/mkdocs.yml"
  echo "- [$REPO_NAME]($REPO_NAME/index.md)" >> "$MKDOCS_DIR/docs/index.md"
done

# Close nav with Archives section
# NOTE: external URLs cannot be used in MkDocs nav - link is inside archives.md instead
# Using /rawfiles path to avoid any conflict with MkDocs generated output
cat >> "$MKDOCS_DIR/mkdocs.yml" << EOF
  - Archives: archives.md
EOF

# ---- 9. Build MkDocs ----
echo "Building MkDocs site..." >> "$LOG"
cd "$MKDOCS_DIR"
if mkdocs build --quiet 2>> "$LOG"; then
  # ---- 10. Deploy to Apache ----
  echo "Deploying to Apache..." >> "$LOG"
  rsync -a --delete --exclude="/rawfiles" "$MKDOCS_DIR/site/" "$WWW_DIR/" 2>> "$LOG"
  chown -R apache:apache "$WWW_DIR"
else
  echo "ERROR: MkDocs build failed, keeping the current website" >> "$LOG"
fi
remove_build_files

# ---- 11. Summary ----
TOTAL_SIZE=$(du -sh "$ARCHIVE_DIR" 2>/dev/null | cut -f1)
TOTAL_FILES=$(find "$ARCHIVE_DIR" -name "*.tar.gz" | wc -l)
echo "Total archives: $TOTAL_FILES, Size: $TOTAL_SIZE" >> "$LOG"
echo "DONE: $(date '+%Y-%m-%d %H:%M')" >> "$LOG"
deactivate
