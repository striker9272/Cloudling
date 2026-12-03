#!/usr/bin/env bash
# install-openai-service.sh — install, configure, or remove the Cloudling
# OpenAI-compatible service (systemd unit + env file + wrapper).
#
# Modes:
#   (install — default)  Write the env file (single source of truth), wrapper, and
#       systemd unit; optionally install a prebuilt binary and enable/restart the
#       service. Run with no required flags on a terminal to get an interactive
#       wizard; pass flags for non-interactive / CI use.
#   --uninstall          Stop and disable the service, then remove the unit,
#       wrapper, env file, and runtime binary. By default also removes the
#       work/sandbox/ui-data directories and *.bak-* backups (use --keep-data to keep
#       them). Data dir paths are read from the installed env file (source of truth),
#       so custom locations are cleaned up; an explicit --workdir/--sandbox-dir/
#       --ui-data-dir flag overrides what the env file says.
#
# Nothing here hardcodes a host: every path and name is a flag with a portable
# cloudling-* default, so the fork stays movable across machines.
set -euo pipefail

# --- defaults (cloudling-* canon; all overridable via flags) ---
SERVICE_NAME="cloudling.service"
USER_NAME="$(id -un)"
GROUP_NAME=""
RUNTIME_BIN="/opt/cloudling/bin/cloudling"
# A freshly built binary to install at RUNTIME_BIN. install.sh passes this via
# CLOUDLING_RUNTIME_BIN_SRC for end-to-end setup; --runtime-bin-src overrides it.
RUNTIME_BIN_SRC="${CLOUDLING_RUNTIME_BIN_SRC:-}"
WRAPPER_PATH="/usr/local/bin/cloudling-serve"
ENV_FILE="/etc/cloudling/openai.env"
WORKDIR="/var/lib/cloudling/work"
SANDBOX_DIR="/var/lib/cloudling/sandbox"
TMPDIR_VALUE=""
# bind / served-id / permission resolve with precedence later (flag > existing env
# > built-in default); start empty so we can tell "flag passed" from "use existing".
DEFAULT_BIND="127.0.0.1:4097"
DEFAULT_SERVED_MODEL_ID="cloudling"
BIND=""
OPENAI_BASE_URL=""
BACKEND_MODEL=""
SERVED_MODEL_ID=""
PERMISSION_MODE=""
TOOL_ACCESS=""
WEBSEARCH_URL=""
API_KEY=""
ENABLE_SERVICE=0
RESTART_SERVICE=0
DRY_RUN=0
UNINSTALL=0
ASSUME_YES=0
KEEP_DATA=0
# Built-in web UI mode: serve the chat page and let the user configure the engine
# in the browser, so the wizard skips all backend questions. All overridable.
UI_MODE=0
UI_TOKEN=""
UI_DATA_DIR="/var/lib/cloudling/ui"
# Track whether a data dir was pinned with an explicit flag. When it was not,
# `--uninstall` discovers the real path from the installed env file (source of truth),
# so a custom install is cleaned up without re-passing every --*-dir flag. Precedence:
# flag > env file > built-in default.
WORKDIR_SET=0
SANDBOX_DIR_SET=0
UI_DATA_DIR_SET=0

usage() {
  cat <<'USAGE'
Usage:
  install-openai-service.sh [options]              # install / configure
  install-openai-service.sh --uninstall [options]  # remove the service

Install (no required flags on a terminal -> interactive wizard):
  --base-url URL              OpenAI-compatible backend base URL
  --backend-model MODEL       backend/adaptor model id sent to the provider
  --served-model-id MODEL     model id exposed to clients. Default: cloudling.

Built-in web UI mode (configure the engine in the browser, not here):
  --ui                        enable UI mode: serve the chat page; skip backend questions.
  --ui-token VALUE            CLOUDLING_UI_TOKEN guarding /ui/*. Auto-generated if omitted.
  --ui-data-dir PATH          UI dialog/preset storage. Default: /var/lib/cloudling/ui

Common options:
  --service NAME              systemd service name. Default: cloudling.service
  --user USER                 service user. Default: current user.
  --group GROUP               service group. Default: USER.
  --runtime-bin PATH          installed cloudling runtime binary. Default: /opt/cloudling/bin/cloudling
  --runtime-bin-src PATH      install this binary to --runtime-bin before setup.
  --wrapper PATH              wrapper script. Default: /usr/local/bin/cloudling-serve
  --env-file PATH             environment file. Default: /etc/cloudling/openai.env
  --workdir PATH              neutral agent working directory. Default: /var/lib/cloudling/work
  --sandbox-dir PATH          sandbox directory. Default: /var/lib/cloudling/sandbox
  --tmpdir PATH               TMPDIR. Default: SANDBOX_DIR/tmp.
  --bind ADDR                 bind address. Default: 127.0.0.1:4097.
  --tool-access MODE           Server tool access: off, ask (new installs), or full.
  --permission-mode MODE      Legacy permission mode for migration.
  --websearch-url URL         optional CLAWD_WEB_SEARCH_BASE_URL.
  --api-key VALUE             optional OPENAI_API_KEY. If omitted, an existing env value is kept.
  --enable                    enable the systemd service.
  --restart                   restart the systemd service after install.
  --dry-run                   print actions without changing anything.
  -y, --yes                   do not prompt for confirmation (required for non-interactive uninstall).
  -h, --help                  show this help.

Uninstall:
  --uninstall                 remove the service named by --service and its files.
  --keep-data                 keep the work/sandbox directories and *.bak-* backups.
                              (Data dir paths are read from --env-file unless pinned by
                              an explicit --workdir/--sandbox-dir/--ui-data-dir flag.)

Design:
  - Installs systemd service + env + wrapper for the OpenAI-compatible Cloudling server.
  - Uses a neutral workdir by default via --workdir.
  - Does not build the binary; install a prebuilt one via --runtime-bin-src, or use
    deploy-openai-server.sh to build and replace it.
  - Does not hardcode local host paths or model names; everything is a flag/default.
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --service) SERVICE_NAME="${2:-}"; shift 2 ;;
    --service=*) SERVICE_NAME="${1#*=}"; shift ;;
    --user) USER_NAME="${2:-}"; shift 2 ;;
    --user=*) USER_NAME="${1#*=}"; shift ;;
    --group) GROUP_NAME="${2:-}"; shift 2 ;;
    --group=*) GROUP_NAME="${1#*=}"; shift ;;
    --runtime-bin) RUNTIME_BIN="${2:-}"; shift 2 ;;
    --runtime-bin=*) RUNTIME_BIN="${1#*=}"; shift ;;
    --runtime-bin-src) RUNTIME_BIN_SRC="${2:-}"; shift 2 ;;
    --runtime-bin-src=*) RUNTIME_BIN_SRC="${1#*=}"; shift ;;
    --wrapper) WRAPPER_PATH="${2:-}"; shift 2 ;;
    --wrapper=*) WRAPPER_PATH="${1#*=}"; shift ;;
    --env-file) ENV_FILE="${2:-}"; shift 2 ;;
    --env-file=*) ENV_FILE="${1#*=}"; shift ;;
    --workdir) WORKDIR="${2:-}"; WORKDIR_SET=1; shift 2 ;;
    --workdir=*) WORKDIR="${1#*=}"; WORKDIR_SET=1; shift ;;
    --sandbox-dir) SANDBOX_DIR="${2:-}"; SANDBOX_DIR_SET=1; shift 2 ;;
    --sandbox-dir=*) SANDBOX_DIR="${1#*=}"; SANDBOX_DIR_SET=1; shift ;;
    --tmpdir) TMPDIR_VALUE="${2:-}"; shift 2 ;;
    --tmpdir=*) TMPDIR_VALUE="${1#*=}"; shift ;;
    --bind) BIND="${2:-}"; shift 2 ;;
    --bind=*) BIND="${1#*=}"; shift ;;
    --base-url) OPENAI_BASE_URL="${2:-}"; shift 2 ;;
    --base-url=*) OPENAI_BASE_URL="${1#*=}"; shift ;;
    --backend-model) BACKEND_MODEL="${2:-}"; shift 2 ;;
    --backend-model=*) BACKEND_MODEL="${1#*=}"; shift ;;
    --served-model-id) SERVED_MODEL_ID="${2:-}"; shift 2 ;;
    --served-model-id=*) SERVED_MODEL_ID="${1#*=}"; shift ;;
    --tool-access) TOOL_ACCESS="${2:-}"; shift 2 ;;
    --tool-access=*) TOOL_ACCESS="${1#*=}"; shift ;;
    --permission-mode) PERMISSION_MODE="${2:-}"; shift 2 ;;
    --permission-mode=*) PERMISSION_MODE="${1#*=}"; shift ;;
    --websearch-url) WEBSEARCH_URL="${2:-}"; shift 2 ;;
    --websearch-url=*) WEBSEARCH_URL="${1#*=}"; shift ;;
    --api-key) API_KEY="${2:-}"; shift 2 ;;
    --api-key=*) API_KEY="${1#*=}"; shift ;;
    --enable) ENABLE_SERVICE=1; shift ;;
    --restart) RESTART_SERVICE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --keep-data) KEEP_DATA=1; shift ;;
    --ui) UI_MODE=1; shift ;;
    --ui-token) UI_TOKEN="${2:-}"; shift 2 ;;
    --ui-token=*) UI_TOKEN="${1#*=}"; shift ;;
    --ui-data-dir) UI_DATA_DIR="${2:-}"; UI_DATA_DIR_SET=1; shift 2 ;;
    --ui-data-dir=*) UI_DATA_DIR="${1#*=}"; UI_DATA_DIR_SET=1; shift ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "FAIL: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

fail() {
  echo "FAIL: $*" >&2
  exit 2
}

need() {
  local name="$1" value="$2"
  [ -n "$value" ] || fail "missing $name"
}

if [ -z "$GROUP_NAME" ]; then
  GROUP_NAME="$USER_NAME"
fi

if [ "$(id -u)" = "0" ]; then
  SUDO=()
else
  SUDO=(sudo)
fi

run() {
  echo "+ $*"
  if [ "$DRY_RUN" != "1" ]; then
    "$@"
  fi
}

existing_var() {
  local key="$1"
  if [ -f "$ENV_FILE" ]; then
    grep -E "^${key}=" "$ENV_FILE" | tail -1 | cut -d= -f2- || true
  fi
}

gen_token() {  # print a random hex token for CLOUDLING_UI_TOKEN
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24
  elif [ -r /dev/urandom ]; then
    head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'
  else
    fail "cannot generate a UI token: install openssl or pass --ui-token"
  fi
}

confirm() {  # confirm "question" -> returns 0 to proceed, else aborts
  local q="$1" reply
  [ "$ASSUME_YES" = "1" ] && return 0
  if [ ! -t 0 ]; then
    fail "refusing to proceed non-interactively; pass --yes to confirm"
  fi
  read -r -p "$q [y/N]: " reply
  case "${reply:-N}" in
    y|Y) return 0 ;;
    *) echo "aborted."; exit 0 ;;
  esac
}

# ---------------------------------------------------------------------------
# Uninstall mode
# ---------------------------------------------------------------------------

do_uninstall() {
  local unit="/etc/systemd/system/$SERVICE_NAME"

  # Source of truth for data dirs is the installed env file: read the real paths from
  # it so a custom install (e.g. a relocated CLOUDLING_UI_DATA_DIR holding dialogs.sqlite) is
  # actually removed, not the defaults. An explicit --*-dir flag still wins; if the env
  # file is missing/unreadable, existing_var yields empty and we keep the flag/default.
  local from_env
  if [ "$WORKDIR_SET" != "1" ]; then
    from_env="$(existing_var CLOUDLING_WORKING_DIRECTORY)"
    [ -n "$from_env" ] && WORKDIR="$from_env"
  fi
  if [ "$SANDBOX_DIR_SET" != "1" ]; then
    from_env="$(existing_var CLOUDLING_SANDBOX_DIR)"
    [ -n "$from_env" ] && SANDBOX_DIR="$from_env"
  fi
  if [ "$UI_DATA_DIR_SET" != "1" ]; then
    from_env="$(existing_var CLOUDLING_UI_DATA_DIR)"
    [ -n "$from_env" ] && UI_DATA_DIR="$from_env"
  fi

  echo "Uninstall plan"
  echo "  service:      $SERVICE_NAME"
  echo "  unit:         $unit"
  echo "  wrapper:      $WRAPPER_PATH"
  echo "  env-file:     $ENV_FILE"
  echo "  runtime-bin:  $RUNTIME_BIN"
  if [ "$KEEP_DATA" = "1" ]; then
    echo "  data:         kept (workdir, sandbox, ui-data, and *.bak-* backups left in place)"
  else
    echo "  workdir:      $WORKDIR (removed)"
    echo "  sandbox-dir:  $SANDBOX_DIR (removed)"
    echo "  ui-data-dir:  $UI_DATA_DIR (removed if present)"
    echo "  backups:      *.bak-* for unit/wrapper/env/bin (removed)"
  fi
  echo "  dry-run:      $DRY_RUN"
  echo

  if [ "$DRY_RUN" = "1" ]; then
    echo "Dry-run complete. No changes made."
    return 0
  fi

  confirm "Remove the service and files above?"

  run "${SUDO[@]}" systemctl stop "$SERVICE_NAME" || true
  run "${SUDO[@]}" systemctl disable "$SERVICE_NAME" || true

  local f
  for f in "$unit" "$WRAPPER_PATH" "$ENV_FILE" "$RUNTIME_BIN"; do
    if [ -e "$f" ]; then
      run "${SUDO[@]}" rm -f "$f"
    fi
  done

  if [ "$KEEP_DATA" != "1" ]; then
    local d
    for d in "$WORKDIR" "$SANDBOX_DIR" "$UI_DATA_DIR"; do
      if [ -d "$d" ]; then
        run "${SUDO[@]}" rm -rf "$d"
      fi
    done
    shopt -s nullglob
    local baks=( "$unit".bak-* "$WRAPPER_PATH".bak-* "$ENV_FILE".bak-* "$RUNTIME_BIN".bak-* )
    shopt -u nullglob
    if [ "${#baks[@]}" -gt 0 ]; then
      run "${SUDO[@]}" rm -f "${baks[@]}"
    fi
  fi

  run "${SUDO[@]}" systemctl daemon-reload
  run "${SUDO[@]}" systemctl reset-failed "$SERVICE_NAME" || true

  echo
  echo "Uninstall complete."
}

if [ "$UNINSTALL" = "1" ]; then
  do_uninstall
  exit 0
fi

# ---------------------------------------------------------------------------
# Interactive wizard (install mode, on a terminal, when essentials are missing)
# ---------------------------------------------------------------------------

ask() {  # ask "Prompt" "default" -> echoes the answer (default if empty)
  local prompt="$1" def="${2:-}" reply
  if [ -n "$def" ]; then
    read -r -p "$prompt [$def]: " reply
    printf '%s' "${reply:-$def}"
  else
    read -r -p "$prompt: " reply
    printf '%s' "$reply"
  fi
}

run_wizard() {
  echo "=== Cloudling — service setup ==="

  local mode
  read -r -p 'Setup type: [1] built-in web UI (set the engine in the browser), [2] classic API (configure here) [1]: ' mode
  case "${mode:-1}" in
    2) UI_MODE=0 ;;
    *) UI_MODE=1 ;;
  esac

  if [ "$UI_MODE" = "1" ]; then
    echo
    echo "Built-in web UI: the model/engine is configured later in the browser."
    echo "Bind to 127.0.0.1 for local-only access; to open from another computer use"
    echo "0.0.0.0:<port> (or this machine's LAN address)."
    BIND="$(ask 'Bind address' "$BIND")"
    SERVED_MODEL_ID="$(ask 'Served model id (shown to clients)' "$SERVED_MODEL_ID")"
    local start_reply
    read -r -p "Start now and enable on boot? [Y/n]: " start_reply
    case "${start_reply:-Y}" in y|Y) ENABLE_SERVICE=1; RESTART_SERVICE=1 ;; esac
    echo
    echo "--- Summary ---"
    echo "  mode:            built-in web UI (engine configured in the browser)"
    echo "  served model id: $SERVED_MODEL_ID"
    echo "  bind:            $BIND"
    echo "  tool access:     set in the UI"
    echo "  service:         $SERVICE_NAME (user=$USER_NAME)"
    echo "  paths:           bin=$RUNTIME_BIN, env=$ENV_FILE, ui-data=$UI_DATA_DIR"
    echo
    confirm "Proceed?"
    return 0
  fi

  echo "Press Enter to accept the [default]. You only need your backend + a served model id."
  echo

  while :; do
    OPENAI_BASE_URL="$(ask 'Backend base URL (OpenAI-compatible, e.g. http://127.0.0.1:8000/v1)' '')"
    [ -n "$OPENAI_BASE_URL" ] || { echo "  required: backend base URL" >&2; continue; }
    case "$OPENAI_BASE_URL" in
      http://?*|https://?*) break ;;
      *) echo "  invalid: must start with http:// or https:// and include a host" >&2 ;;
    esac
  done

  BACKEND_MODEL="$(ask 'Backend model id (the model your backend serves)' '')"
  [ -n "$BACKEND_MODEL" ] || fail "backend model id is required"

  read -r -s -p "Backend API key (leave blank if your backend needs none): " API_KEY; echo

  SERVED_MODEL_ID="$(ask 'Served model id (shown to Open WebUI)' "$SERVED_MODEL_ID")"
  BIND="$(ask 'Bind address' "$BIND")"
  TOOL_ACCESS="$(ask 'Tool access (off | ask | full)' "${TOOL_ACCESS:-ask}")"
  WEBSEARCH_URL="$(ask 'Web search backend URL (optional; JSON/SearXNG, e.g. http://127.0.0.1:8888/search?format=json)' "$WEBSEARCH_URL")"

  local start_reply
  read -r -p "Start now and enable on boot? [Y/n]: " start_reply
  case "${start_reply:-Y}" in
    y|Y) ENABLE_SERVICE=1; RESTART_SERVICE=1 ;;
  esac

  echo
  echo "--- Summary ---"
  echo "  backend URL:     $OPENAI_BASE_URL"
  echo "  backend model:   $BACKEND_MODEL"
  echo "  api key:         $( [ -n "$API_KEY" ] && echo '(set)' || echo '(none)')"
  echo "  served model id: $SERVED_MODEL_ID"
  echo "  bind:            $BIND"
  echo "  tool access:     ${TOOL_ACCESS:-use saved settings}"
  [ -n "$WEBSEARCH_URL" ] && echo "  web search:      $WEBSEARCH_URL"
  [ -n "$RUNTIME_BIN_SRC" ] && echo "  install binary:  $RUNTIME_BIN_SRC -> $RUNTIME_BIN"
  echo "  service:         $SERVICE_NAME (user=$USER_NAME)"
  echo "  paths:           bin=$RUNTIME_BIN, env=$ENV_FILE, workdir=$WORKDIR"
  echo
  confirm "Proceed?"
}

# Resolve bind / served-id / permission with precedence: an explicit flag wins,
# else carry over the value from an existing env file (so re-running the installer
# never silently resets a configured service), else the built-in default. Resolved
# before the wizard so its prompts show the effective default too.
[ -n "$BIND" ]            || BIND="$(existing_var CLOUDLING_OPENAI_BIND)"
[ -n "$BIND" ]            || BIND="$DEFAULT_BIND"
[ -n "$SERVED_MODEL_ID" ] || SERVED_MODEL_ID="$(existing_var CLOUDLING_SERVED_MODEL_ID)"
[ -n "$SERVED_MODEL_ID" ] || SERVED_MODEL_ID="$DEFAULT_SERVED_MODEL_ID"
[ -n "$PERMISSION_MODE" ] || PERMISSION_MODE="$(existing_var CLAW_PERMISSION_MODE)"
[ -n "$TOOL_ACCESS" ] || TOOL_ACCESS="$(existing_var CLOUDLING_TOOL_ACCESS)"

if [ "$UI_MODE" != "1" ] && [ -z "$OPENAI_BASE_URL" ] && [ -t 0 ]; then
  run_wizard
fi

# ---------------------------------------------------------------------------
# Install mode
# ---------------------------------------------------------------------------

if [ "$UI_MODE" != "1" ]; then
  need "--base-url" "$OPENAI_BASE_URL"
  need "--backend-model" "$BACKEND_MODEL"
fi
need "--served-model-id" "$SERVED_MODEL_ID"

if [ "$UI_MODE" != "1" ]; then
  case "$OPENAI_BASE_URL" in
    http://?*|https://?*) ;;
    *) fail "--base-url must start with http:// or https:// and include a host (got: $OPENAI_BASE_URL)" ;;
  esac
fi

if [ -n "$RUNTIME_BIN_SRC" ] && [ ! -f "$RUNTIME_BIN_SRC" ]; then
  fail "--runtime-bin-src not found: $RUNTIME_BIN_SRC"
fi

if [ -z "$TMPDIR_VALUE" ]; then
  TMPDIR_VALUE="${SANDBOX_DIR%/}/tmp"
fi

if [ -z "$API_KEY" ]; then
  API_KEY="$(existing_var OPENAI_API_KEY)"
fi

if [ -z "$WEBSEARCH_URL" ]; then
  WEBSEARCH_URL="$(existing_var CLAWD_WEB_SEARCH_BASE_URL)"
fi

# UI mode: the engine is optional here (it can be set in the browser), but on a
# re-run carry over an already-configured engine so --ui alone doesn't drop it.
if [ "$UI_MODE" = "1" ]; then
  [ -n "$OPENAI_BASE_URL" ] || OPENAI_BASE_URL="$(existing_var OPENAI_BASE_URL)"
  [ -n "$BACKEND_MODEL" ]   || BACKEND_MODEL="$(existing_var OPENAI_MODEL)"
fi

# UI mode: reuse an existing token on re-runs, otherwise generate one.
if [ "$UI_MODE" = "1" ] && [ -z "$UI_TOKEN" ]; then
  UI_TOKEN="$(existing_var CLOUDLING_UI_TOKEN)"
  [ -n "$UI_TOKEN" ] || UI_TOKEN="$(gen_token)"
fi

UNIT_PATH="/etc/systemd/system/$SERVICE_NAME"
TMP_ENV="$(mktemp)"
TMP_WRAPPER="$(mktemp)"
TMP_UNIT="$(mktemp)"

cleanup() {
  rm -f "$TMP_ENV" "$TMP_WRAPPER" "$TMP_UNIT"
}
trap cleanup EXIT

{
  if [ -n "$API_KEY" ]; then
    printf 'OPENAI_API_KEY=%s\n' "$API_KEY"
  fi
  # In UI mode the engine may be unset here and configured in the browser later;
  # only write these when present so the UI's first-run setup screen triggers.
  if [ -n "$OPENAI_BASE_URL" ]; then
    printf 'OPENAI_BASE_URL=%s\n' "$OPENAI_BASE_URL"
  fi
  if [ -n "$BACKEND_MODEL" ]; then
    printf 'OPENAI_MODEL=%s\n' "$BACKEND_MODEL"
  fi
  printf 'CLOUDLING_SERVED_MODEL_ID=%s\n' "$SERVED_MODEL_ID"
  printf 'CLOUDLING_OPENAI_BIND=%s\n' "$BIND"
  if [ -n "$PERMISSION_MODE" ]; then printf 'CLAW_PERMISSION_MODE=%s\n' "$PERMISSION_MODE"; fi
  if [ -n "$TOOL_ACCESS" ]; then printf 'CLOUDLING_TOOL_ACCESS=%s\n' "$TOOL_ACCESS"; fi
  printf 'CLOUDLING_WORKING_DIRECTORY=%s\n' "$WORKDIR"
  printf 'CLOUDLING_SANDBOX_DIR=%s\n' "$SANDBOX_DIR"
  printf 'TMPDIR=%s\n' "$TMPDIR_VALUE"
  if [ -n "$WEBSEARCH_URL" ]; then
    printf 'CLAWD_WEB_SEARCH_BASE_URL=%s\n' "$WEBSEARCH_URL"
  fi
  if [ "$UI_MODE" = "1" ]; then
    printf 'CLOUDLING_OPENAI_UI=1\n'
    printf 'CLOUDLING_UI_DATA_DIR=%s\n' "$UI_DATA_DIR"
    printf 'CLOUDLING_OPENAI_ENV_FILE=%s\n' "$ENV_FILE"
    if [ -n "$UI_TOKEN" ]; then
      printf 'CLOUDLING_UI_TOKEN=%s\n' "$UI_TOKEN"
    fi
  fi
} > "$TMP_ENV"

cat > "$TMP_WRAPPER" <<EOF
#!/usr/bin/env bash
set -euo pipefail

BIND="\${CLOUDLING_OPENAI_BIND:-127.0.0.1:4097}"
WORKDIR="\${CLOUDLING_WORKING_DIRECTORY:-$WORKDIR}"

if [ "\${CLOUDLING_OPENAI_UI:-0}" = "1" ]; then
  # UI mode: the engine can be set in the browser, so no backend is required to start.
  if [ ! -d "\$WORKDIR" ]; then
    echo "missing CLOUDLING_WORKING_DIRECTORY: \$WORKDIR" >&2
    exit 66
  fi
  cd "\$WORKDIR"
  exec "$RUNTIME_BIN" \\
    openai-serve --bind "\$BIND" --ui
fi

if [ -z "\${OPENAI_MODEL:-}" ]; then
  echo "missing OPENAI_MODEL" >&2
  exit 64
fi

if [ -z "\${OPENAI_BASE_URL:-}" ]; then
  echo "missing OPENAI_BASE_URL" >&2
  exit 64
fi

if [ ! -d "\$WORKDIR" ]; then
  echo "missing CLOUDLING_WORKING_DIRECTORY: \$WORKDIR" >&2
  exit 66
fi

cd "\$WORKDIR"

exec "$RUNTIME_BIN" \\
  openai-serve --bind "\$BIND"
EOF

# UI "save & restart" exits 0 deliberately; only Restart=always brings it back up.
RESTART_POLICY="on-failure"
if [ "$UI_MODE" = "1" ]; then
  RESTART_POLICY="always"
fi

cat > "$TMP_UNIT" <<EOF
[Unit]
Description=Cloudling OpenAI-compatible API server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER_NAME
Group=$GROUP_NAME
WorkingDirectory=$WORKDIR
EnvironmentFile=$ENV_FILE
ExecStart=$WRAPPER_PATH
Restart=$RESTART_POLICY
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

echo "Install plan"
echo "  service:      $SERVICE_NAME"
echo "  unit:         $UNIT_PATH"
echo "  user/group:   $USER_NAME:$GROUP_NAME"
echo "  runtime-bin:  $RUNTIME_BIN"
echo "  runtime-src:  ${RUNTIME_BIN_SRC:-<none>}"
echo "  wrapper:      $WRAPPER_PATH"
echo "  env-file:     $ENV_FILE"
echo "  workdir:      $WORKDIR"
echo "  sandbox-dir:  $SANDBOX_DIR"
echo "  tmpdir:       $TMPDIR_VALUE"
echo "  bind:         $BIND"
echo "  base-url:     $OPENAI_BASE_URL"
echo "  backend:      $BACKEND_MODEL"
echo "  served-id:    $SERVED_MODEL_ID"
echo "  tool access:  ${TOOL_ACCESS:-use saved settings}"
echo "  websearch:    ${WEBSEARCH_URL:-<none>}"
echo "  mode:         $([ "$UI_MODE" = "1" ] && echo 'built-in web UI' || echo 'classic API')"
if [ "$UI_MODE" = "1" ]; then
  echo "  ui-data-dir:  $UI_DATA_DIR"
  echo "  ui-token:     <set; shown after install>"
fi
echo "  enable:       $ENABLE_SERVICE"
echo "  restart:      $RESTART_SERVICE"
echo "  dry-run:      $DRY_RUN"
echo

echo "--- env file preview, redacted ---"
sed -E 's/(API_KEY|AUTH_TOKEN|TOKEN|SECRET|PASSWORD)=.*/\1=<redacted>/' "$TMP_ENV"

echo
echo "--- wrapper preview ---"
sed -n '1,160p' "$TMP_WRAPPER"

echo
echo "--- unit preview ---"
sed -n '1,160p' "$TMP_UNIT"

if [ "$DRY_RUN" = "1" ]; then
  echo
  echo "Dry-run complete. No changes made."
  exit 0
fi

TS="$(date +%Y%m%d-%H%M%S)"
for target in "$ENV_FILE" "$WRAPPER_PATH" "$UNIT_PATH"; do
  if [ -e "$target" ]; then
    run "${SUDO[@]}" cp -a "$target" "$target.bak-$TS"
  fi
done

run "${SUDO[@]}" mkdir -p "$(dirname "$ENV_FILE")" "$(dirname "$WRAPPER_PATH")" "$WORKDIR" "$SANDBOX_DIR" "$TMPDIR_VALUE"
run "${SUDO[@]}" chown "$USER_NAME:$GROUP_NAME" "$WORKDIR" "$SANDBOX_DIR" "$TMPDIR_VALUE"
run "${SUDO[@]}" chmod 755 "$WORKDIR" "$SANDBOX_DIR" "$TMPDIR_VALUE"

if [ "$UI_MODE" = "1" ]; then
  run "${SUDO[@]}" mkdir -p "$UI_DATA_DIR"
  run "${SUDO[@]}" chown "$USER_NAME:$GROUP_NAME" "$UI_DATA_DIR"
  run "${SUDO[@]}" chmod 755 "$UI_DATA_DIR"
fi

# UI "save & restart" rewrites the env file as the service user → it needs group write.
ENV_MODE=0640
if [ "$UI_MODE" = "1" ]; then
  ENV_MODE=0660
fi
run "${SUDO[@]}" install -m "$ENV_MODE" -o root -g "$GROUP_NAME" "$TMP_ENV" "$ENV_FILE"
run "${SUDO[@]}" install -m 0755 -o root -g root "$TMP_WRAPPER" "$WRAPPER_PATH"
run "${SUDO[@]}" install -m 0644 -o root -g root "$TMP_UNIT" "$UNIT_PATH"

if [ -n "$RUNTIME_BIN_SRC" ]; then
  if [ -e "$RUNTIME_BIN" ]; then
    run "${SUDO[@]}" cp -a "$RUNTIME_BIN" "$RUNTIME_BIN.bak-$TS"
  fi
  run "${SUDO[@]}" install -D -m 0755 "$RUNTIME_BIN_SRC" "$RUNTIME_BIN"
fi

run "${SUDO[@]}" systemctl daemon-reload

if [ "$ENABLE_SERVICE" = "1" ]; then
  run "${SUDO[@]}" systemctl enable "$SERVICE_NAME"
fi

if [ "$RESTART_SERVICE" = "1" ]; then
  run "${SUDO[@]}" systemctl restart "$SERVICE_NAME"
fi

echo
echo "Install complete."
if [ "$UI_MODE" = "1" ]; then
  ui_host="$BIND"
  case "$BIND" in
    0.0.0.0:*|"[::]:"*|"*:"*) ui_host="<this-machine-address>:${BIND##*:}" ;;
  esac
  echo
  echo "Built-in web UI is enabled."
  echo "  Open:      http://$ui_host/"
  echo "  UI token:  $UI_TOKEN"
  echo "  Enter the token in the browser, then set your engine (model + base URL) in the"
  echo "  UI's General settings — saving there restarts the service with your model."
fi
echo "Verify:"
echo "  systemctl status $SERVICE_NAME --no-pager"
echo "  systemctl cat $SERVICE_NAME"
