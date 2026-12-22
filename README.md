# GitHub Mirror – Local Documentation Server

A self-hosted solution that automatically mirrors all your GitHub repositories to a local Apache web server with full Markdown rendering, file downloads, and versioned archives.

---

## Features

- 📄 Renders all Markdown files using MkDocs Material theme
- 📁 Browse and download all repository files directly from the web
- 📦 Download any repository as a ZIP archive on demand
- 🗄️ Versioned `.tar.gz` archives – created only when changes are detected
- 🔄 Automatic hourly sync via cron
- 🔒 HTTPS support with your own certificates
- 🧹 Archives automatically cleaned up by age and count per repository

---

## Navigation Structure

The web interface uses a **3-tab top menu** that stays clean regardless of how many projects you have:

```
┌──────────────────────────────────────────────────┐
│  Home  │  Projects  │  Archives                  │  ← top tabs
└──────────────────────────────────────────────────┘
│                      │                           │
│  left sidebar        │  page content             │
│  ─────────────       │                           │
│  Projects            │                           │
│  ├── repo-one        │                           │
│  ├── repo-two        │                           │
│  ├── repo-three      │                           │
│  └── ...             │                           │
│                      │                           │
└──────────────────────┴───────────────────────────┘
```

All repositories appear in the **left sidebar** under the Projects tab – fully scrollable, no overflow in the top bar.

---

## Requirements

- Alma Linux 8.x (or compatible RHEL-based distro)
- Apache HTTP Server with `mod_ssl`, `mod_headers`, `mod_rewrite`
- Python 3.11
- Git, rsync, zip
- GitHub Personal Access Token

---

## Directory Structure

```
/opt/github-mirror/
├── repos/          # cloned repositories (raw git)
├── mkdocs/         # MkDocs project (generated, emptied after each deploy)
├── archive/        # versioned .tar.gz archives  ← physical location
└── venv/           # Python virtual environment

/var/www/html/docs/ # Apache DocumentRoot (MkDocs output)
/var/www/cgi-bin/   # CGI scripts
/var/log/github-mirror/sync.log
```

---

## Installation

### 1. System update and dependencies

```bash
dnf update -y
dnf install -y epel-release
dnf install -y httpd mod_ssl mod_headers git rsync zip python3.11
```

### 2. Firewall

```bash
firewall-cmd --permanent --add-service=http
firewall-cmd --permanent --add-service=https
firewall-cmd --reload
```

### 3. Enable Apache

```bash
systemctl enable httpd
systemctl start httpd
```

### 4. Python virtual environment and MkDocs

```bash
mkdir -p /opt/github-mirror/repos
mkdir -p /opt/github-mirror/mkdocs/docs
mkdir -p /opt/github-mirror/archive
mkdir -p /var/www/html/docs
mkdir -p /var/log/github-mirror

python3.11 -m venv /opt/github-mirror/venv
source /opt/github-mirror/venv/bin/activate
pip install --upgrade pip
pip install mkdocs mkdocs-material
mkdocs --version
deactivate
```

> **Note:** Alma Linux 8 ships with Python 3.6 by default. Always use `python3.11` explicitly – do not use the system `pip3` as it will install an incompatible older version of MkDocs.

### 5. GitHub Personal Access Token

1. Go to **GitHub → Settings → Developer settings → Personal access tokens → Tokens (classic)**
2. Click **Generate new token (classic)**
3. Set a name (e.g. `github-mirror`) and expiration
4. Select scope: **`repo`** (reads both public and private repositories)
5. Copy the token – it is shown only once!

### 6. Deploy scripts

```bash
# Sync script
cp sync-github.sh /opt/github-mirror/sync-github.sh
chmod +x /opt/github-mirror/sync-github.sh

# Edit and fill in your values
nano /opt/github-mirror/sync-github.sh

# CGI download script
cp download-repo.cgi /var/www/cgi-bin/download-repo.cgi
chmod +x /var/www/cgi-bin/download-repo.cgi
```

### 7. SSL certificates

Place your certificate files in `/etc/httpd/certs/`:

```
/etc/httpd/certs/server.pem   # domain certificate
/etc/httpd/certs/server.key   # private key
/etc/httpd/certs/server.ca    # CA / chain certificate
```

```bash
mkdir -p /etc/httpd/certs
chmod 700 /etc/httpd/certs
```

### 8. Archive directory permissions

Apache must be able to read the archive directory:

```bash
chmod -R 755 /opt/github-mirror/archive
chown -R root:apache /opt/github-mirror/archive
```

### 9. Apache configuration

```bash
cp github-mirror.conf /etc/httpd/conf.d/github-mirror.conf

# Verify syntax
httpd -t

# Restart Apache
systemctl restart httpd
```

### 10. First run

```bash
/opt/github-mirror/sync-github.sh

# Watch the log
tail -f /var/log/github-mirror/sync.log
```

### 11. Cron – hourly sync

```bash
crontab -e
```

```cron
0 * * * * /opt/github-mirror/sync-github.sh
```

---

## Configuration

Edit `/opt/github-mirror/sync-github.sh` and set these variables:

| Variable | Description | Example |
|----------|-------------|---------|
| `GITHUB_USER` | Your GitHub username | `your-username` |
| `GITHUB_TOKEN` | Personal Access Token | `ghp_xxxxxxxxxxxx` |
| `SITE_URL` | Public URL of your server | `https://docs.example.com` |
| `KEEP_DAYS` | Delete archives older than this many days | `30` |
| `KEEP_MAX` | Keep at most this many newest archives per repository (`0` = no limit) | `10` |
| `KEEP_MIN` | Always keep this many newest archives per repository, regardless of age | `1` |

### Freeing disk space manually

```bash
# Show what would be deleted, change nothing
/opt/github-mirror/sync-github.sh --cleanup --dry-run

# Apply retention now and remove MkDocs build files
/opt/github-mirror/sync-github.sh --cleanup
```

The website lists the deleted archives until the next regular sync.

---

## How It Works

```
GitHub API
    ↓  (every hour via cron)
sync-github.sh
    ├── git clone / git pull  →  /opt/github-mirror/repos/
    ├── on change: tar.gz     →  /opt/github-mirror/archive/
    └── MkDocs build          →  /var/www/html/docs/
                                        ↓
                                  Apache serves
                              https://docs.example.com/
```

### Archive logic

Archives are created **only when a change is detected**:

```bash
OLD_HASH=$(git rev-parse HEAD)
git pull
NEW_HASH=$(git rev-parse HEAD)

if [ "$OLD_HASH" != "$NEW_HASH" ]; then
    # create .tar.gz snapshot
fi
```

Retention (`KEEP_DAYS`, `KEEP_MAX`, `KEEP_MIN`) is applied on each run.

### ZIP on demand

Clicking **Download entire project as ZIP** on any project page calls:

```
https://docs.example.com/cgi-bin/download-repo.cgi?repo=REPO_NAME
```

The CGI script streams the ZIP directly to the browser with no temporary file on disk.

---

## Resync Archives

The script includes a `--resync-archives` flag that scans all local repositories, removes corrupt archives, and rebuilds any that are missing.

```bash
# Step 1 – rebuild missing/corrupt archives
/opt/github-mirror/sync-github.sh --resync-archives

# Step 2 – regenerate the website to reflect the new archives
/opt/github-mirror/sync-github.sh
```

### When to use resync

| Situation | Action needed |
|-----------|---------------|
| Normal operation | Nothing – cron handles everything automatically |
| Repository changed on GitHub | Nothing – normal sync archives it automatically |
| New repository added on GitHub | Nothing – cloned and archived on next hourly sync |
| Script had a bug that produced corrupt archives | Run `--resync-archives` |
| Archive files deleted manually from disk | Run `--resync-archives` |
| Server migration or restore from backup | Run `--resync-archives` |
| Archives shown on web but files not downloadable | Run `--resync-archives` |

> `--resync-archives` is a **recovery tool** – in normal operation you will never need it.

---

## Web Interface

| URL | Description |
|-----|-------------|
| `https://docs.example.com/` | Home – list of all projects |
| `https://docs.example.com/REPO_NAME/` | Project page with files and archive links |
| `https://docs.example.com/archives/` | MkDocs archive overview with download links |
| `https://docs.example.com/rawfiles/` | Apache directory listing of raw `.tar.gz` files |
| `https://docs.example.com/cgi-bin/download-repo.cgi?repo=NAME` | Download repo as ZIP |

---

## Important Notes

### Naming conventions – avoid path conflicts

MkDocs generates static HTML into `/var/www/html/docs/`. Apache `Alias` directives can conflict if they share a path with MkDocs output:

| URL path | Used for | Why this name |
|----------|----------|---------------|
| `/rawfiles/` | Apache Alias → `.tar.gz` files | Not `archive` – MkDocs must never generate a conflicting directory |
| `/archives/` | MkDocs page – archive overview | Not `archive` – same reason |

### Physical directory vs URL path

The archive directory on disk and the URL path are **intentionally different names**:

```
Physical location:  /opt/github-mirror/archive/
Apache URL:         /rawfiles/  →  Alias points to /opt/github-mirror/archive/
Script variable:    ARCHIVE_DIR="/opt/github-mirror/archive/"  ← always the physical path
```

> The script must always reference the **physical path**, not the URL path.

### rsync excludes `/rawfiles`

The deploy step uses `--exclude="/rawfiles"` to prevent rsync from overwriting the Apache Alias path:

```bash
rsync -a --delete --exclude="/rawfiles" "$MKDOCS_DIR/site/" "$WWW_DIR/"
```

### Content-Disposition only on .tar.gz

The `Content-Disposition: attachment` header is applied **only to `.tar.gz` files** using `LocationMatch`, not to the entire directory. This ensures the directory listing renders in the browser while archive files trigger a download:

```apache
<LocationMatch "^/rawfiles/.*\.tar\.gz$">
    Header set Content-Disposition "attachment"
    AddType application/x-tar .gz
</LocationMatch>
```

### MkDocs nav does not support external URLs

External links cannot be used in the MkDocs `nav:` block – MkDocs generates an empty HTML page instead. All external links are placed inside page content as HTML anchor tags.

### tar --exclude argument order

The `--exclude` flag must come **before** the `-C` and source path arguments:

```bash
# ❌ wrong – --exclude has no effect
tar -czf output.tar.gz -C /repos REPO_NAME --exclude='.git'

# ✅ correct
tar -czf output.tar.gz --exclude='.git' -C /repos REPO_NAME
```

### SELinux

If SELinux is enabled on your system:

```bash
setsebool -P httpd_unified 1
restorecon -Rv /var/www/html/docs
```

---

## License

MIT
