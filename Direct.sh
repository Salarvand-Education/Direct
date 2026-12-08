#!/usr/bin/env bash
#
# Direct.sh - VPS setup for direct configs
#
# Installs nginx and deploys a random static website template to the web root.
# Run with --help for the list of environment variables.

set -euo pipefail

# ─── Constants & configuration ──────────────────────────────────────────────

readonly SCRIPT_NAME="Direct.sh"
readonly SCRIPT_VERSION="2.3.0"
readonly RAW_URL="https://raw.githubusercontent.com/Salarvand-Education/Direct/main/Direct.sh"

readonly DEFAULT_TEMPLATE_REPO="Salarvand-Education/website-templates"
readonly DEFAULT_TEMPLATE_BRANCH="HEAD"   # HEAD = the repo's default branch (it is "master", not "main")
readonly DEFAULT_WEB_ROOT="/var/www/html"
readonly DEFAULT_LOG_FILE="/var/log/direct-setup.log"

# Overridable via environment
TEMPLATE_REPO="${TEMPLATE_REPO:-$DEFAULT_TEMPLATE_REPO}"
TEMPLATE_BRANCH="${TEMPLATE_BRANCH:-$DEFAULT_TEMPLATE_BRANCH}"   # HEAD, branch, tag or commit
TEMPLATE_SHA256="${TEMPLATE_SHA256:-}"
WEB_ROOT="${WEB_ROOT:-$DEFAULT_WEB_ROOT}"
WORK_DIR="${WORK_DIR:-${TMPDIR:-/tmp}}"
LOG_FILE="${LOG_FILE:-$DEFAULT_LOG_FILE}"
LOG_LEVEL="${LOG_LEVEL:-1}"
LOG_JSON="${LOG_JSON:-false}"
SKIP_PACKAGES="${SKIP_PACKAGES:-false}"
SKIP_TEMPLATE="${SKIP_TEMPLATE:-false}"
SKIP_ROOT_CHECK="${SKIP_ROOT_CHECK:-false}"
SKIP_OS_CHECK="${SKIP_OS_CHECK:-false}"
SKIP_SERVER_INFO="${SKIP_SERVER_INFO:-false}"
DRY_RUN="${DRY_RUN:-false}"

readonly -a PACKAGES=(nginx curl jq unzip)

# Runtime state
TMP_DIR=""
ZIP_FILE=""
REPO_DIR=""
LOG_READY=false
TOP_DIR=""
SELECTED_TEMPLATE=""
TEMPLATE_NAME=""
SERVER_IP="Unknown"
SERVER_COUNTRY="Unknown"
SERVER_ISP="Unknown"

# ─── Logging ────────────────────────────────────────────────────────────────

readonly LOG_DEBUG=0 LOG_INFO=1 LOG_WARN=2 LOG_ERROR=3
readonly -a LEVEL_NAMES=(DEBUG INFO WARN ERROR)

# Lightweight UI: one glyph per level and muted 256-color accents. Plenty of
# terminals lack emoji width handling, so everything here is single-width.
if [[ -t 1 && ${NO_COLOR:-} == "" && ${TERM:-} != dumb ]]; then
  readonly -a LEVEL_COLORS=($'\033[38;5;245m' $'\033[38;5;111m' $'\033[38;5;179m' $'\033[38;5;174m')
  readonly -a LEVEL_GLYPHS=('·' '›' '!' '✗')
  readonly NC=$'\033[0m'
  readonly BOLD=$'\033[1m'
  readonly DIM=$'\033[2m'
  readonly ACCENT=$'\033[38;5;111m'
  readonly OK_GREEN=$'\033[38;5;114m'
else
  readonly -a LEVEL_COLORS=('' '' '' '')
  readonly -a LEVEL_GLYPHS=('-' '>' '!' 'x')
  readonly NC='' BOLD='' DIM='' ACCENT='' OK_GREEN=''
fi

# A bad LOG_LEVEL would break the arithmetic in log(), so sanitize it first.
[[ $LOG_LEVEL =~ ^[0-3]$ ]] || LOG_LEVEL=$LOG_INFO

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

log() {
  local level=$1
  shift
  local msg="$*"
  local name=${LEVEL_NAMES[$level]}

  # The log file always receives every level; the console is filtered.
  if [[ $LOG_READY == true ]]; then
    local ts
    if [[ $LOG_JSON == true ]]; then
      # printf's %()T avoids a date subshell on every log line.
      TZ=UTC0 printf -v ts '%(%Y-%m-%dT%H:%M:%SZ)T' -1
      printf '{"timestamp":"%s","level":"%s","message":"%s"}\n' \
        "$ts" "$name" "$(json_escape "$msg")"
    else
      printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1
      printf '[%s] [%s] %s\n' "$ts" "$name" "$msg"
    fi >>"$LOG_FILE" 2>/dev/null || true
  fi

  (( level >= LOG_LEVEL )) || return 0
  local line
  printf -v line '%s%s%s %s' "${LEVEL_COLORS[level]}" "${LEVEL_GLYPHS[level]}" "$NC" "$msg"
  if (( level >= LOG_WARN )); then
    printf '%s\n' "$line" >&2
  else
    printf '%s\n' "$line"
  fi
}

debug() { log "$LOG_DEBUG" "$*"; }
info()  { log "$LOG_INFO" "$*"; }
warn()  { log "$LOG_WARN" "$*"; }
error() { log "$LOG_ERROR" "$*"; }
die()   { error "$*"; exit 1; }

init_logging() {
  if [[ $DRY_RUN == true ]]; then
    return 0
  fi
  if ! { mkdir -p "$(dirname "$LOG_FILE")" && touch "$LOG_FILE"; } 2>/dev/null; then
    LOG_FILE="/tmp/direct-setup.log"
    touch "$LOG_FILE" 2>/dev/null || return 0
  fi
  LOG_READY=true
}

cleanup() {
  if [[ -n $TMP_DIR && -d $TMP_DIR ]]; then
    rm -rf "$TMP_DIR"
  fi
}

# ─── Command helpers ────────────────────────────────────────────────────────

# run <description> <command> [args...]
# Runs a command (no shell, so no quoting problems), logs its output to the log
# file and honors DRY_RUN.
run() {
  local desc=$1
  shift
  if [[ $DRY_RUN == true ]]; then
    info "[DRY-RUN] $desc"
    return 0
  fi
  debug "Running: $*"
  if "$@" >>"$LOG_FILE" 2>&1; then
    debug "OK: $desc"
  else
    local rc=$?
    error "Failed: $desc (exit $rc) - see $LOG_FILE"
    return "$rc"
  fi
}

# retry <description> <command> [args...]  (3 tries, exponential backoff)
retry() {
  local desc=$1
  shift
  local max=3 delay=2 attempt
  for (( attempt = 1; attempt <= max; attempt++ )); do
    run "$desc (try $attempt/$max)" "$@" && return 0
    if (( attempt < max )); then
      warn "Retrying in ${delay}s..."
      sleep "$delay"
      delay=$(( delay * 2 ))
    fi
  done
  error "Gave up after $max tries: $desc"
  return 1
}

# ─── Validation & environment checks ────────────────────────────────────────

validate_config() {
  [[ $TEMPLATE_REPO =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] \
    || die "Invalid TEMPLATE_REPO: '$TEMPLATE_REPO' (expected owner/name)"
  [[ $TEMPLATE_BRANCH =~ ^[A-Za-z0-9._/-]+$ ]] \
    || die "Invalid TEMPLATE_BRANCH: '$TEMPLATE_BRANCH'"

  # The existing web root is moved away during deploy, so refuse dangerous paths.
  WEB_ROOT=${WEB_ROOT%/}
  case $WEB_ROOT in
    ""|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/proc|/root|/run|/sbin|/sys|/tmp|/usr|/var)
      die "Refusing unsafe WEB_ROOT: '${WEB_ROOT:-/}'" ;;
    /*) ;;
    *) die "WEB_ROOT must be an absolute path: '$WEB_ROOT'" ;;
  esac
}

check_root() {
  if [[ $SKIP_ROOT_CHECK == true || $DRY_RUN == true ]]; then
    return 0
  fi
  (( EUID == 0 )) || die "Need root (try sudo)"
}

check_os() {
  if [[ $SKIP_OS_CHECK == true ]]; then
    info "Skipping OS check"
    return 0
  fi

  local id="" like="" name="unknown"
  if [[ -r /etc/os-release ]]; then
    IFS='|' read -r id like name < <(
      # shellcheck disable=SC1091
      . /etc/os-release
      printf '%s|%s|%s\n' "${ID:-}" "${ID_LIKE:-}" "${PRETTY_NAME:-unknown}"
    ) || true
  fi

  case " $id $like " in
    *" debian "*|*" ubuntu "*)
      info "OS: $name" ;;
    *)
      warn "Only Debian/Ubuntu are tested (found: $name). nginx's default web root differs there, so you may need to point nginx at $WEB_ROOT yourself." ;;
  esac
}

# ─── Packages ───────────────────────────────────────────────────────────────

install_packages() {
  if [[ $SKIP_PACKAGES == true ]]; then
    info "Skipping package install (SKIP_PACKAGES=true)"
    local cmd
    for cmd in "${PACKAGES[@]}"; do
      command -v "$cmd" >/dev/null 2>&1 \
        || die "SKIP_PACKAGES=true but '$cmd' is not installed"
    done
    return 0
  fi

  # On a re-run everything is usually installed already, and apt update is
  # slow - so check first and skip the package-manager work entirely then.
  local cmd
  local -a missing=()
  for cmd in "${PACKAGES[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if (( ${#missing[@]} == 0 )); then
    info "Packages already installed: ${PACKAGES[*]}"
    return 0
  fi

  info "Installing: ${missing[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    retry "apt update" apt-get update
    retry "apt install" apt-get install -y "${missing[@]}"
  elif command -v dnf >/dev/null 2>&1; then
    retry "dnf install" dnf install -y "${missing[@]}"
  elif command -v apk >/dev/null 2>&1; then
    retry "apk add" apk add --no-cache "${missing[@]}"
  else
    die "No supported package manager (apt-get, dnf, apk). Install ${PACKAGES[*]} yourself and set SKIP_PACKAGES=true"
  fi
  info "Packages done"
}

# ─── Server info (informational only, never fatal) ──────────────────────────

lookup_geo() {
  local json out

  # One jq call per service: pull all three fields as a TSV row.
  if json=$(curl -fsS --max-time 10 'http://ip-api.com/json/?fields=status,query,country,isp' 2>/dev/null) \
      && out=$(jq -r 'select(.status == "success") | [.query // "Unknown", .country // "Unknown", .isp // "Unknown"] | @tsv' <<<"$json" 2>/dev/null) \
      && [[ -n $out ]]; then
    IFS=$'\t' read -r SERVER_IP SERVER_COUNTRY SERVER_ISP <<<"$out"
    return 0
  fi

  debug "ip-api failed, trying ipinfo.io..."
  if json=$(curl -fsS --max-time 10 'https://ipinfo.io/json' 2>/dev/null) \
      && out=$(jq -r 'select(.ip) | [.ip, .country // "Unknown", .org // "Unknown"] | @tsv' <<<"$json" 2>/dev/null) \
      && [[ -n $out ]]; then
    IFS=$'\t' read -r SERVER_IP SERVER_COUNTRY SERVER_ISP <<<"$out"
    return 0
  fi

  return 1
}

get_server_info() {
  if [[ $SKIP_SERVER_INFO == true ]]; then
    info "Skipping server info (SKIP_SERVER_INFO=true)"
    SERVER_IP="127.0.0.1"
    SERVER_COUNTRY="Test"
    SERVER_ISP="Test"
    return 0
  fi

  info "Getting server info..."
  if command -v jq >/dev/null 2>&1; then
    # No IP is passed on purpose: the services report the caller's *public* IP,
    # which differs from the local one on NATed VPSes.
    lookup_geo || warn "Geo lookup failed; continuing without it"
  else
    warn "jq not available; skipping geo lookup"
  fi

  if [[ $SERVER_IP == Unknown ]]; then
    SERVER_IP=$(hostname -I 2>/dev/null | awk '{print $1}') || true
    SERVER_IP=${SERVER_IP:-Unknown}
  fi
  info "IP: $SERVER_IP | Country: $SERVER_COUNTRY | ISP: $SERVER_ISP"
}

# ─── Template handling ──────────────────────────────────────────────────────

verify_checksum() {
  local file=$1 expected=${2,,} actual
  if [[ -z $expected ]]; then
    warn "TEMPLATE_SHA256 not set; skipping checksum verification"
    return 0
  fi
  actual=$(sha256sum "$file" | awk '{print $1}')
  [[ $actual == "$expected" ]] || die "Checksum mismatch: expected $expected, got $actual"
  info "Checksum verified"
}

download_template() {
  if [[ $DRY_RUN != true && -z $TEMPLATE_SHA256 ]] && command -v git >/dev/null 2>&1; then
    fetch_template_repo
  else
    download_template_zip
  fi
}

# Preferred path: partial clone (trees only) and then fetch the blobs of just
# the one chosen template. The full zip of the templates repo is ~270 MB;
# this downloads a few MB instead.
fetch_template_repo() {
  local url="https://github.com/${TEMPLATE_REPO}.git"
  info "Fetching $TEMPLATE_REPO@$TEMPLATE_BRANCH (partial clone)"

  if [[ $DRY_RUN == true ]]; then
    info "[DRY-RUN] Would fetch $url"
    TEMPLATE_NAME="template-1"
    SELECTED_TEMPLATE="(dry-run)"
    return 0
  fi

  mkdir -p "$WORK_DIR"
  TMP_DIR=$(mktemp -d "${WORK_DIR%/}/direct.XXXXXX")
  REPO_DIR="$TMP_DIR/repo"

  run "Init repo" git init -q "$REPO_DIR"
  run "Add remote" git -C "$REPO_DIR" remote add origin "$url"
  # Fetch into a local ref: a bare "fetch origin HEAD" leaves no ref that
  # later commands can resolve.
  retry "Fetch template repo" git -C "$REPO_DIR" fetch -q --depth 1 --filter=blob:none origin "${TEMPLATE_BRANCH}:refs/heads/tpl"
}

download_template_zip() {
  local url="https://github.com/${TEMPLATE_REPO}/archive/${TEMPLATE_BRANCH}.zip"
  info "Downloading $TEMPLATE_REPO@$TEMPLATE_BRANCH (zip)"

  if [[ $DRY_RUN == true ]]; then
    info "[DRY-RUN] Would download $url"
    TEMPLATE_NAME="template-1"
    SELECTED_TEMPLATE="(dry-run)"
    return 0
  fi

  mkdir -p "$WORK_DIR"
  TMP_DIR=$(mktemp -d "${WORK_DIR%/}/direct.XXXXXX")
  ZIP_FILE="$TMP_DIR/template.zip"

  retry "Download template" curl -fsSL --connect-timeout 15 --max-time 180 -o "$ZIP_FILE" "$url"
  [[ -s $ZIP_FILE ]] || die "Downloaded archive is empty"
  verify_checksum "$ZIP_FILE" "$TEMPLATE_SHA256"
}

# The archive is only *listed* here (fast); just the chosen template is
# extracted afterwards, instead of unpacking all 150+ templates every run.
select_random_template() {
  info "Picking random template..."

  if [[ $DRY_RUN == true ]]; then
    SELECTED_TEMPLATE="(dry-run)"
    TEMPLATE_NAME="template-1"
    info "Using: $TEMPLATE_NAME (dry-run)"
    return 0
  fi

  local -a entries=() candidates=()
  local -A seen=()
  local e name

  if [[ -n $REPO_DIR ]]; then
    # git path: list tree entries of the fetched commit (no blobs downloaded).
    TOP_DIR=""
    mapfile -t entries < <(git -C "$REPO_DIR" ls-tree --name-only refs/heads/tpl)
    for e in "${entries[@]}"; do
      [[ -n $e ]] || continue
      [[ -n ${seen[$e]:-} ]] && continue
      seen[$e]=1
      case ${e,,} in
        assets|.*|readme*|_config.yml|license*) ;;
        *) candidates+=("$e") ;;
      esac
    done
  else
    mapfile -t entries < <(unzip -Z1 "$ZIP_FILE")

    # A GitHub archive always contains exactly one top-level directory
    # (<repo>-<ref>), whatever TEMPLATE_REPO / TEMPLATE_BRANCH are.
    TOP_DIR=${entries[0]%%/*}
    [[ -n $TOP_DIR ]] || die "Downloaded archive is empty"

    # Top-level directories, minus the repo clutter (same filter as before).
    for e in "${entries[@]}"; do
      name=${e#*/}
      [[ $name == */* ]] || continue   # top-level file, not a template dir
      name=${name%%/*}
      [[ -n ${seen[$name]:-} ]] && continue
      seen[$name]=1
      case ${name,,} in
        assets|.*|readme*|_config.yml|license*) ;;
        *) candidates+=("$name") ;;
      esac
    done
  fi

  (( ${#candidates[@]} > 0 )) || die "No templates found"

  TEMPLATE_NAME=${candidates[RANDOM % ${#candidates[@]}]}
  info "Using: $TEMPLATE_NAME"
}

extract_template() {
  if [[ $DRY_RUN == true ]]; then
    info "[DRY-RUN] Would extract $TEMPLATE_NAME"
    return 0
  fi

  if [[ -n $REPO_DIR ]]; then
    # Download this template's files in parallel from raw.githubusercontent.com.
    # A git checkout fetches every blob one at a time (~16s for 33 files);
    # 8 parallel curls took ~5s on the test server.
    # Only the files a website needs: templates also ship .md/docs/PSDs we
    # never serve, and every skipped file is one less download.
    local sha
    sha=$(git -C "$REPO_DIR" rev-parse refs/heads/tpl)

    local -a files=()
    local f
    while IFS= read -r f; do
      case ${f,,} in
        *.html|*.htm|*.css|*.js|*.json|*.php|*.png|*.jpg|*.jpeg|*.gif|*.svg|*.webp|*.ico|*.woff|*.woff2|*.ttf|*.eot|*.otf|*.mp4|*.webm|*.pdf)
          files+=("$f") ;;
      esac
    done < <(git -C "$REPO_DIR" ls-tree -r --name-only refs/heads/tpl -- "$TEMPLATE_NAME")

    SELECTED_TEMPLATE="$REPO_DIR/$TEMPLATE_NAME"
    if (( ${#files[@]} > 0 )); then
      mkdir -p "$SELECTED_TEMPLATE"
      # shellcheck disable=SC2016 # expands inside the inner bash, on purpose
      run "Download $TEMPLATE_NAME (${#files[@]} files, parallel)" \
        bash -c 'dir=$1 repo=$2 sha=$3; shift 3; cd "$dir" || exit 1
          dl() {
            local f=$1 url
            # File names may contain spaces or # (e.g. "slider - copy.css"),
            # so percent-encode each path segment before building the URL.
            url="https://raw.githubusercontent.com/$2/$3/"
            local IFS=/
            local -a segs=($f)
            local seg i
            for i in "${!segs[@]}"; do
              seg=${segs[$i]}
              seg=${seg//%/%25}
              seg=${seg// /%20}
              seg=${seg//#/%23}
              seg=${seg//\?/%3F}
              segs[$i]=$seg
            done
            url+=$(IFS=/; echo "${segs[*]}")
            curl -fsSL --create-dirs -o "$f" "$url"
          }
          export -f dl
          printf "%s\n" "$@" | xargs -P 8 -I{} bash -c '"'"'dl "$1" "$2" "$3"'"'"' _ {} "$repo" "$sha"' \
        _ "$REPO_DIR" "$TEMPLATE_REPO" "$sha" "${files[@]}"
    else
      warn "No web files found in $TEMPLATE_NAME; checking out the whole template"
      run "Checkout $TEMPLATE_NAME" git -C "$REPO_DIR" -c advice.detachedHead=false checkout -q \
        refs/heads/tpl -- "$TEMPLATE_NAME"
    fi
    [[ -d $SELECTED_TEMPLATE ]] || die "Download failed: $TEMPLATE_NAME not found"
  else
    local extract="$TMP_DIR/extract"
    mkdir -p "$extract"
    run "Extract $TEMPLATE_NAME" unzip -q "$ZIP_FILE" "$TOP_DIR/$TEMPLATE_NAME/*" -d "$extract"

    SELECTED_TEMPLATE="$extract/$TOP_DIR/$TEMPLATE_NAME"
    [[ -d $SELECTED_TEMPLATE ]] || die "Extraction failed: $TEMPLATE_NAME not found in archive"
  fi

  # Same as before: markdown files are not part of a template.
  run "Remove markdown files" find "$SELECTED_TEMPLATE" -type f -name '*.md' -delete
  info "Extracted: $SELECTED_TEMPLATE"
}

detect_web_user() {
  local user=""
  # Prefer the user nginx is actually configured to run as.
  user=$(nginx -T 2>/dev/null | awk '$1 == "user" { gsub(/;/, "", $2); print $2; exit }') || true
  if [[ -n $user ]] && id "$user" >/dev/null 2>&1; then
    echo "$user"
    return 0
  fi
  for user in www-data nginx apache; do
    if id "$user" >/dev/null 2>&1; then
      echo "$user"
      return 0
    fi
  done
  return 1
}

deploy_template() {
  info "Deploying $TEMPLATE_NAME to $WEB_ROOT..."

  if [[ -d $WEB_ROOT && -n $(ls -A "$WEB_ROOT" 2>/dev/null) ]]; then
    local backup
    backup="${WEB_ROOT}.backup.$(date +%s)"
    run "Back up existing web root to $backup" mv "$WEB_ROOT" "$backup"
  fi

  run "Create web root" mkdir -p "$WEB_ROOT"
  run "Copy template files" cp -a "$SELECTED_TEMPLATE/." "$WEB_ROOT/"

  local web_user
  if web_user=$(detect_web_user); then
    run "Set owner to $web_user" chown -R "$web_user:$web_user" "$WEB_ROOT"
  else
    warn "No web user (www-data/nginx/apache) found; leaving ownership as is"
  fi
  run "Set permissions" chmod -R 'u=rwX,go=rX' "$WEB_ROOT"

  info "Deployed: $TEMPLATE_NAME"
}

# ─── nginx ──────────────────────────────────────────────────────────────────

has_systemd() {
  command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

restart_nginx() {
  info "Restarting nginx..."
  run "Test nginx config" nginx -t

  if has_systemd; then
    run "Enable nginx" systemctl enable nginx || warn "Could not enable nginx at boot"
    run "Restart nginx" systemctl restart nginx
  elif command -v rc-service >/dev/null 2>&1; then
    run "Enable nginx" rc-update add nginx default || warn "Could not enable nginx at boot"
    run "Restart nginx" rc-service nginx restart
  else
    run "Restart nginx" service nginx restart
  fi

  if [[ $DRY_RUN == true ]]; then
    return 0
  fi

  local attempt
  for attempt in 1 2 3 4 5; do
    if curl -fsS --max-time 5 -o /dev/null http://127.0.0.1/ 2>/dev/null; then
      info "Nginx health check passed"
      return 0
    fi
    sleep 0.5
  done
  warn "Nginx health check failed (is port 80 used by another service?)"
}

nginx_state() {
  local state=""
  if has_systemd; then
    state=$(systemctl is-active nginx 2>/dev/null || true)
  elif pgrep -x nginx >/dev/null 2>&1; then
    state="running"
  fi
  echo "${state:-unknown}"
}

# ─── CLI ────────────────────────────────────────────────────────────────────

show_help() {
  cat <<EOF
$SCRIPT_NAME v$SCRIPT_VERSION - VPS setup for direct configs

Usage:
  bash <(curl -fsSL $RAW_URL)
  $SCRIPT_NAME [-h|--help] [-v|--version]

Environment variables:
  TEMPLATE_REPO     GitHub repo with templates   (default: $DEFAULT_TEMPLATE_REPO)
  TEMPLATE_BRANCH   HEAD, branch, tag or commit  (default: $DEFAULT_TEMPLATE_BRANCH = repo default branch)
  TEMPLATE_SHA256   Expected SHA256 of the template zip (optional)
  WEB_ROOT          Web root directory           (default: $DEFAULT_WEB_ROOT)
  WORK_DIR          Parent dir for temp files    (default: \$TMPDIR or /tmp)
  LOG_FILE          Log file path                (default: $DEFAULT_LOG_FILE)
  LOG_LEVEL         0=DEBUG 1=INFO 2=WARN 3=ERROR (default: 1)
  LOG_JSON          JSON structured log file     (default: false)
  SKIP_PACKAGES     Skip package install         (default: false)
  SKIP_TEMPLATE     Skip template deploy         (default: false)
  SKIP_ROOT_CHECK   Skip root check              (default: false)
  SKIP_OS_CHECK     Skip OS check                (default: false)
  SKIP_SERVER_INFO  Skip IP/country/ISP lookup   (default: false)
  DRY_RUN           Print actions, change nothing (default: false)

Examples:
  DRY_RUN=true bash <(curl -fsSL $RAW_URL)
  SKIP_TEMPLATE=true bash <(curl -fsSL $RAW_URL)
  TEMPLATE_REPO="me/myrepo" bash <(curl -fsSL $RAW_URL)
  LOG_JSON=true LOG_LEVEL=0 bash <(curl -fsSL $RAW_URL)
EOF
}

parse_args() {
  case ${1:-} in
    "") ;;
    -h|--help)    show_help; exit 0 ;;
    -v|--version) echo "$SCRIPT_NAME v$SCRIPT_VERSION"; exit 0 ;;
    *)            printf 'Unknown option: %s\n\n' "$1" >&2; show_help >&2; exit 2 ;;
  esac
}

# ─── Main ───────────────────────────────────────────────────────────────────

main() {
  parse_args "$@"
  validate_config
  init_logging
  trap cleanup EXIT

  printf '\n  %s%s%s %s%s\n' "$BOLD$ACCENT" "$SCRIPT_NAME" "$NC" "$DIM" "v$SCRIPT_VERSION - VPS setup for direct configs$NC"
  printf '  %s%s%s\n\n' "$DIM" "$TEMPLATE_REPO@$TEMPLATE_BRANCH -> $WEB_ROOT" "$NC"
  if [[ $DRY_RUN == true ]]; then
    warn "DRY RUN - no changes will be made"
  fi

  check_root
  check_os
  install_packages
  get_server_info

  if [[ $SKIP_TEMPLATE == true ]]; then
    info "Skipping template (SKIP_TEMPLATE=true)"
  else
    download_template
    select_random_template
    extract_template
    deploy_template
  fi

  restart_nginx

  local nginx_now
  nginx_now=$(nginx_state)
  printf '\n  %s%s%s\n' "$OK_GREEN" "✓ done" "$NC"
  printf '  %s%-9s%s %s\n' "$DIM" "ip" "$NC" "$SERVER_IP ($SERVER_COUNTRY, $SERVER_ISP)"
  if [[ $SKIP_TEMPLATE != true ]]; then
    printf '  %s%-9s%s %s\n' "$DIM" "template" "$NC" "$TEMPLATE_NAME"
  fi
  printf '  %s%-9s%s %s %s(%s)%s\n\n' "$DIM" "web" "$NC" "$WEB_ROOT" "$DIM" "nginx: $nginx_now" "$NC"
}

main "$@"
