#!/usr/bin/env bash
#
# git-watchdog - switch Git remotes to read-only mode while selected processes run.
#
# While a process matching one of the configured names is running, every remote of
# every repository found under the configured source directories is switched to
# read-only mode:
#   * its fetch URL is replaced with a plain HTTPS URL, and a
#     [credential "<that URL>"] section makes Git ask git-watchdog itself
#     ("git-watchdog credential") for the read-only token of the remote's host
#     (when a token is configured for it),
#   * pushing is disabled by pointing pushurl at an unusable URL.
# When the processes are gone, the original configuration is restored.
#
# The daemon is stateless: the original URLs are kept in each repository's own
# config under the [git-watchdog "<remote>"] section, and any credential section
# of the user's that had to make way under [git-watchdog-credential "<URL>"], so
# the current state can be derived from Git config at any time and reverted exactly.
#
# Works with bash 3.2+ (macOS) and GNU or BSD userlands.

VERSION="0.5.0"
set -o pipefail

# --------------------------------------------------------------------------- paths

REAL_HOME="${SNAP_REAL_HOME:-$HOME}"
if [ -n "${SNAP:-}" ]; then
    # A strictly confined snap cannot reach ~/.config without the
    # super-privileged personal-files interface; use its own data dir instead.
    CONFIG_DIR="${SNAP_USER_COMMON:-$REAL_HOME/snap/git-watchdog/common}"
elif [ -z "${XDG_CONFIG_HOME:-}" ]; then
    CONFIG_DIR="$REAL_HOME/.config/git-watchdog"
else
    CONFIG_DIR="$XDG_CONFIG_HOME/git-watchdog"
fi
CONFIG_FILE="${GIT_WATCHDOG_CONFIG:-$CONFIG_DIR/config.yaml}"
CONFIG_DIR="$(dirname "$CONFIG_FILE")"
RUN_DIR="${GIT_WATCHDOG_RUN_DIR:-/tmp}"
SNAP_ROOT="${GIT_WATCHDOG_SNAP_ROOT:-/snap}" # overridable for tests
USER_ID="$(id -u)"
LOG_FILE="$RUN_DIR/git-watchdog-$USER_ID.log"
LOG_FILE_SHOWN="$LOG_FILE" # where the user finds the log outside the snap
if [ -n "${SNAP:-}" ] && [ "$RUN_DIR" = /tmp ]; then
    # A snap has a private /tmp, which the host sees under /tmp/snap-private-tmp.
    LOG_FILE_SHOWN="/tmp/snap-private-tmp/snap.${SNAP_INSTANCE_NAME:-${SNAP_NAME:-git-watchdog}}$LOG_FILE"
fi
LOCK_DIR="$RUN_DIR/git-watchdog-$USER_ID.lock"
COMPLETION_DIR="$REAL_HOME/.local/share/bash-completion/completions"
BIN_DIR="$REAL_HOME/.local/bin"
LOG_MAX_BYTES=1048576

# Git config section holding the saved original remote configuration.
STATE_SECTION="git-watchdog"
# Push URL used while in read-only mode. Git fails with
# "unable to find remote helper for 'git-watchdog-read-only'", which names the culprit.
BLOCKED_PUSH_URL="git-watchdog-read-only://push-disabled-while-read-only-mode-is-active"
# Git config section holding the saved original [credential "<URL>"] settings.
CRED_STATE_SECTION="git-watchdog-credential"

REQUIRED_TOOLS="git awk sed grep find od pgrep ps sort date sleep mkdir mktemp rm mv chmod ln id tr wc tail cat dirname basename nohup"

# ------------------------------------------------------------------------- globals

DRY_RUN=""
VERBOSE=""
ECHO_LOG=""          # also print log lines to stdout (interactive commands)
LOG_DISABLED=""
CHANGES=0            # changes announced by the last reconcile
ERRORS=0             # errors logged by the last reconcile
REPO_COUNT=0         # repositories checked by the last reconcile

# Loaded configuration; see reset_config for the defaults.
CFG_LOADED=""
CFG_SOURCES=""       # newline separated, expanded paths
CFG_MATCHERS=""      # newline separated
CFG_REMOTES=""       # lines: host<TAB>token<TAB>username
CFG_EXCLUDES=""      # lines: host<TAB>pattern
CFG_CHECK_INTERVAL=""
CFG_RESCAN_INTERVAL=""
CFG_MAX_DEPTH=""

TAB="$(printf '\t')"
NL='
'

# ------------------------------------------------------------------------- helpers

have() { command -v "$1" >/dev/null 2>&1; }

die() { printf 'git-watchdog: %s\n' "$*" >&2; exit 1; }

# Resolve the absolute path of this script, following symlinks (no readlink -f on macOS).
resolve_self() {
    local path="$1" dir link
    case "$path" in */*) ;; *) path="$(command -v -- "$path" 2>/dev/null || printf '%s' "$path")" ;; esac
    while [ -L "$path" ]; do
        dir="$(cd -P "$(dirname "$path")" && pwd)"
        link="$(readlink "$path")"
        case "$link" in /*) path="$link" ;; *) path="$dir/$link" ;; esac
    done
    dir="$(cd -P "$(dirname "$path")" && pwd)"
    printf '%s/%s\n' "$dir" "$(basename "$path")"
}
SELF="$(resolve_self "$0")"

# Hide credentials embedded in URLs: scheme://user:secret@host -> scheme://user:***@host
redact() {
    printf '%s' "$1" | sed -E 's#(://[^/:@[:space:]]*):[^/@[:space:]]+@#\1:***@#g'
}

ensure_log_file() {
    [ -n "$LOG_DISABLED" ] && return 1
    if [ -L "$LOG_FILE" ] || { [ -e "$LOG_FILE" ] && [ ! -O "$LOG_FILE" ]; }; then
        LOG_DISABLED=1
        printf 'git-watchdog: refusing to use log file %s (symlink or not owned by you)\n' "$LOG_FILE_SHOWN" >&2
        return 1
    fi
    if [ ! -e "$LOG_FILE" ]; then
        (umask 077 && : >"$LOG_FILE") 2>/dev/null || { LOG_DISABLED=1; return 1; }
    fi
    chmod 600 "$LOG_FILE" 2>/dev/null
    return 0
}

rotate_log() {
    ensure_log_file || return 0
    local size
    size="$(wc -c <"$LOG_FILE" 2>/dev/null | tr -d ' ')"
    if [ -n "$size" ] && [ "$size" -gt "$LOG_MAX_BYTES" ]; then
        mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null
        ensure_log_file
    fi
}

# log LEVEL MESSAGE...
log() {
    local level="$1" line
    shift
    if [ "$level" = DEBUG ] && [ -z "$VERBOSE" ] && [ -z "$ECHO_LOG" ]; then
        return 0
    fi
    [ "$level" = ERROR ] && ERRORS=$((ERRORS + 1))
    line="$(date '+%Y-%m-%d %H:%M:%S') [$level] $(redact "$*")"
    if ensure_log_file; then
        printf '%s\n' "$line" >>"$LOG_FILE"
    fi
    if [ -n "$ECHO_LOG" ]; then
        printf '%s\n' "$line"
    fi
}

# Run a mutating git command (skipped in dry-run mode; see announce).
# Usage: git_write <repo> <description> <git args...>
git_write() {
    local repo="$1" what="$2" out
    shift 2
    [ -n "$DRY_RUN" ] && return 0
    if ! out="$(git -C "$repo" "$@" 2>&1)"; then
        log ERROR "$repo: failed to $what: $out"
        return 1
    fi
    return 0
}

# git config --unset-all returns 5 when the key does not exist; that is fine.
git_unset_all() {
    local repo="$1" key="$2" out rc
    [ -n "$DRY_RUN" ] && return 0
    out="$(git -C "$repo" config --local --unset-all "$key" 2>&1)"
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 5 ]; then
        log ERROR "$repo: failed to unset $key: $out"
        return 1
    fi
    return 0
}

expand_path() {
    local p="$1"
    # A literal "~" from the config is matched on purpose.
    # shellcheck disable=SC2088
    case "$p" in
        '~') p="$REAL_HOME" ;;
        '~/'*) p="$REAL_HOME/${p#\~/}" ;;
    esac
    p="${p//\$\{HOME\}/$REAL_HOME}"
    p="${p//\$HOME/$REAL_HOME}"
    printf '%s' "$p"
}

# -------------------------------------------------------------------- tool check

missing_tools() {
    local t missing=""
    for t in $REQUIRED_TOOLS; do
        have "$t" || missing="$missing $t"
    done
    printf '%s' "${missing# }"
}

require_tools() {
    local missing
    missing="$(missing_tools)"
    [ -z "$missing" ] && return 0
    die "missing required tools: $missing (run 'git watchdog check' for details)"
}

cmd_check() {
    local t missing
    ui_header check
    for t in $REQUIRED_TOOLS; do
        if have "$t"; then
            report ok "$t" "$(command -v "$t")"
        else
            report error "$t" "missing"
        fi
    done
    missing="$(missing_tools)"
    if t="$(dialog_tool)"; then
        report ok "Dialog" "$t" "(for git watchdog snooze)"
    else
        report warn "Dialog" "none available" "(snooze needs zenity, kdialog or xmessage in a desktop session, or macOS)"
    fi
    [ -n "$missing" ] && add_step "Install the missing tools with your package manager:" "$missing"
    print_steps
    [ -z "$missing" ]
}

# ------------------------------------------------------------------------ config

# awk helpers shared by the config parser and the config writer.
AWK_YAML_FUNCS='
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function unq(s) {
        s = trim(s)
        if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2)
        return s
    }
    function strip_comment(s) { sub(/[ \t]+#.*$/, "", s); return s }
    function indent_of(s) { match(s, /^ */); return RLENGTH }
    # Split "key: value" / "key:" into K and V; returns 0 for anything else.
    function split_kv(s,   i) {
        K = s; V = ""
        if (s ~ /:$/) { K = substr(s, 1, length(s) - 1); return 1 }
        i = index(s, ": ")
        if (i == 0) return 0
        K = substr(s, 1, i - 1); V = trim(substr(s, i + 2))
        return 1
    }
    function key_of(line) { return split_kv(trim(strip_comment(line))) ? unq(K) : "" }
'

# Print the config as normalized, TAB separated records read from stdin:
#   source  <path>
#   matcher <name>
#   remote  <host> <token> <username>
#   exclude <host> <pattern>
#   option  <key> <value>
# Handles the documented (block style) config shape; no YAML tool is needed.
parse_config() {
    awk "$AWK_YAML_FUNCS"'
    function emit(kind, host, v) {
        v = unq(v)
        if (v == "") return
        if (kind == "source") print "source\t" v
        else if (kind == "matcher") print "matcher\t" v
        else if (kind == "exclude") print "exclude\t" host "\t" v
    }
    function emit_flow(kind, host, v,   n, i, parts) {
        v = trim(v)
        if (v !~ /^\[.*\]$/) { emit(kind, host, v); return }
        v = substr(v, 2, length(v) - 2)
        n = split(v, parts, ",")
        for (i = 1; i <= n; i++) emit(kind, host, parts[i])
    }
    function flush_host() {
        if (host != "") print "remote\t" host "\t" token "\t" user
        host = ""; token = ""; user = ""; sub_key = ""
    }
    function kind_of(section) {
        if (section == "source-directories") return "source"
        if (section == "process-name-matchers") return "matcher"
        return ""
    }
    BEGIN { section = ""; host = ""; host_indent = -1 }
    {
        line = $0
        sub(/\r$/, "", line)
        if (line ~ /^[ \t]*(#|$)/) next
        line = strip_comment(line)
        indent = indent_of(line)
        s = trim(substr(line, indent + 1))

        if (s ~ /^-( |$)/) {                               # list item
            item = substr(s, 2)
            if (section == "remote") { if (host != "" && sub_key == "exclude") emit("exclude", host, item) }
            else if (kind_of(section) != "") emit(kind_of(section), "", item)
            next
        }
        if (!split_kv(s)) next
        key = unq(K)

        if (indent == 0) {                                 # top-level key
            if (section == "remote") flush_host()
            section = key; host_indent = -1
            if (V != "" && kind_of(section) != "") emit_flow(kind_of(section), "", V)
            else if (V != "" && (key == "check-interval" || key == "rescan-interval" || key == "max-depth")) print "option\t" key "\t" unq(V)
            next
        }
        if (section != "remote") next
        if (host_indent < 0 || indent <= host_indent) {   # host entry
            flush_host()
            host_indent = indent; host = key
            next
        }
        sub_key = key                                      # host property
        if (key == "read-only-token") token = unq(V)
        else if (key == "username") user = unq(V)
        else if (key == "exclude" && V != "") emit_flow("exclude", host, V)
    }
    END { if (section == "remote") flush_host() }
    '
}

reset_config() {
    CFG_LOADED="" CFG_SOURCES="" CFG_MATCHERS="" CFG_REMOTES="" CFG_EXCLUDES=""
    CFG_CHECK_INTERVAL=5 CFG_RESCAN_INTERVAL=300 CFG_MAX_DEPTH=6
}

# Load the config into CFG_* variables. Returns 1 when there is no config file.
load_config() {
    local dump kind a b c
    reset_config
    if [ ! -r "$CONFIG_FILE" ]; then
        return 1
    fi
    if ! dump="$(parse_config <"$CONFIG_FILE")"; then
        log ERROR "failed to parse $CONFIG_FILE"
        return 1
    fi
    while IFS="$TAB" read -r kind a b c _; do
        case "$kind" in
            source) CFG_SOURCES="$CFG_SOURCES$(expand_path "$a")$NL" ;;
            matcher) CFG_MATCHERS="$CFG_MATCHERS$a$NL" ;;
            remote) CFG_REMOTES="$CFG_REMOTES$a$TAB$b$TAB$c$NL" ;;
            exclude) CFG_EXCLUDES="$CFG_EXCLUDES$a$TAB$b$NL" ;;
            option)
                case "$b" in *[!0-9]* | '') continue ;; esac
                case "$a" in
                    check-interval) CFG_CHECK_INTERVAL="$b" ;;
                    rescan-interval) CFG_RESCAN_INTERVAL="$b" ;;
                    max-depth) CFG_MAX_DEPTH="$b" ;;
                esac
                ;;
        esac
    done <<EOF
$dump
EOF
    [ "$CFG_CHECK_INTERVAL" -ge 1 ] 2>/dev/null || CFG_CHECK_INTERVAL=1
    CFG_LOADED=1
    return 0
}

default_config() {
    cat <<'EOF'
# git-watchdog configuration

# Base paths to look for Git repositories in.
source-directories:
  - $HOME

# Process names that enable read-only mode while running
# (exact process name match; extended regular expressions are allowed).
process-name-matchers:
  - claude
  - claude-desktop

# Optional tuning.
# check-interval: 5      # seconds between process checks
# rescan-interval: 300   # seconds between repository rescans
# max-depth: 6           # how deep to look for repositories in source-directories

# Hosts whose remotes are switched to read-only mode, keyed by host name
# (add ":port" for HTTP(S) remotes on a custom port). Add hosts with
# "git watchdog init <host>". When no host is listed, all remotes of all
# repositories are processed: pushing is disabled, fetch URLs stay unchanged.
#
# remote:
#   gitlab.com:
#     read-only-token: glpat-xxxxxxxxxxxxxxxxxxxx
#     username: oauth2          # optional, user name sent with the token
#     exclude:                  # optional, project paths (globs) to leave alone
#       - group/project
remote:
EOF
}

# Set or replace the read-only token of a host in the config file.
# The token is passed through the environment so it never appears in argv.
config_set_token() {
    local host="$1" tmp
    tmp="$(mktemp "$CONFIG_DIR/.config.yaml.XXXXXX")" || return 1
    config_set_token_awk "$host" <"$CONFIG_FILE" >"$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp" && mv -f "$tmp" "$CONFIG_FILE"
}

config_set_token_awk() {
    GWD_HOST="$1" awk "$AWK_YAML_FUNCS"'
    function token_line(ind,   t) {
        t = ENVIRON["GWD_TOKEN"]; gsub(/\\/, "\\\\", t); gsub(/"/, "\\\"", t)
        return sprintf("%" ind "s", "") "read-only-token: \"" t "\""
    }
    function host_block(ind) {
        print sprintf("%" ind "s", "") host ":"
        print token_line(ind + 2)
    }
    function close_remote() {
        if (in_remote && !done) { host_block(host_indent >= 0 ? host_indent : 2); done = 1 }
        in_remote = 0
    }
    BEGIN { host = ENVIRON["GWD_HOST"]; host_indent = -1 }
    {
        line = $0
        blank = (line ~ /^[ \t]*(#|$)/)
        ind = indent_of(line)

        if (pending && !blank) {                  # first line after the target host
            pending = 0
            if (ind > host_indent && line !~ /^ *- /) {
                if (key_of(line) == "read-only-token") { print token_line(ind); done = 1; next }
                print token_line(ind); done = 1
            } else {
                print token_line(host_indent + 2); done = 1; in_target = 0
            }
        }
        if (!blank && ind == 0 && line !~ /^-/) {  # top-level key
            if (in_remote) { close_remote(); in_target = 0 }
            if (key_of(line) == "remote") {
                seen_remote = 1; in_remote = 1
                if (line !~ /:[ \t]*(#.*)?$/) { print "remote:"; next }   # e.g. "remote: {}"
            }
            print; next
        }
        if (in_remote && !blank && line !~ /^ *- /) {
            if (host_indent < 0) host_indent = ind
            if (ind <= host_indent) {
                in_target = (key_of(line) == host)
                if (in_target) { print; pending = 1; next }
            } else if (in_target && done && key_of(line) == "read-only-token") {
                next                              # drop duplicate token lines
            }
        }
        print
    }
    END {
        if (pending) { print token_line(host_indent + 2); done = 1 }
        if (in_remote) close_remote()
        if (!seen_remote) { print "remote:"; host_block(2) }
    }
    '
}

# --------------------------------------------------------------- remote matching

# parse_url URL -> sets URL_SCHEME URL_HOST URL_PORT URL_PATH; returns 1 for local paths.
parse_url() {
    local url="$1" auth
    local re_std='^([A-Za-z][A-Za-z0-9+.-]*)://([^/]*)(/.*)?$'
    local re_scp='^([^@/:]+@)?([^/:]+):(.+)$'
    URL_SCHEME="" URL_HOST="" URL_PORT="" URL_PATH=""
    if [[ $url =~ $re_std ]]; then
        URL_SCHEME="${BASH_REMATCH[1]}"
        auth="${BASH_REMATCH[2]}"
        URL_PATH="${BASH_REMATCH[3]}"
        case "$URL_SCHEME" in file) return 1 ;; esac
        auth="${auth##*@}"
        case "$auth" in
            *:*) URL_HOST="${auth%%:*}" URL_PORT="${auth#*:}" ;;
            *) URL_HOST="$auth" ;;
        esac
    elif [[ $url =~ $re_scp ]]; then
        URL_SCHEME="ssh"
        URL_HOST="${BASH_REMATCH[2]}"
        URL_PATH="${BASH_REMATCH[3]}"
    else
        return 1
    fi
    URL_PATH="${URL_PATH#/}"
    [ -n "$URL_HOST" ] && [ -n "$URL_PATH" ]
}

# remote_config_for -> uses URL_*; sets RC_KEY RC_TOKEN RC_USER.
# Returns 1 when the host is not configured. With no hosts configured at all,
# every remote matches without a token.
remote_config_for() {
    local key token user
    RC_KEY="" RC_TOKEN="" RC_USER=""
    if [ -z "$CFG_REMOTES" ]; then
        RC_KEY="$URL_HOST"
        return 0
    fi
    while IFS="$TAB" read -r key token user; do
        [ -n "$key" ] || continue
        if [ "$key" = "$URL_HOST" ] || [ "$key" = "$URL_HOST:$URL_PORT" ]; then
            RC_KEY="$key" RC_TOKEN="$token" RC_USER="$user"
            return 0
        fi
    done <<EOF
$CFG_REMOTES
EOF
    return 1
}

# is_excluded -> uses RC_KEY and URL_PATH.
is_excluded() {
    local project="${URL_PATH%/}" host pattern
    project="${project%.git}"
    while IFS="$TAB" read -r host pattern; do
        [ "$host" = "$RC_KEY" ] || continue
        pattern="${pattern#/}"
        pattern="${pattern%/}"
        pattern="${pattern%.git}"
        [ -n "$pattern" ] || continue
        # Unquoted pattern on purpose: allow globs such as group/*.
        # shellcheck disable=SC2053
        if [[ $project == $pattern ]] || [[ $project == $pattern/* ]]; then
            return 0
        fi
    done <<EOF
$CFG_EXCLUDES
EOF
    return 1
}

# Build the read-only URL for the parsed remote (uses URL_* and RC_*). It carries
# no credentials: the [credential "<this URL>"] section written next to it has
# Git ask "git-watchdog credential" for the token. Being scoped to the full URL
# (not just the host), the section leaves excluded projects on the same host alone.
read_only_url() {
    local scheme="https" authority
    [ "$URL_SCHEME" = "http" ] && scheme="http"
    authority="$URL_HOST"
    case "$URL_SCHEME" in http | https) [ -n "$URL_PORT" ] && authority="$URL_HOST:$URL_PORT" ;; esac
    case "$RC_KEY" in *:*) authority="$RC_KEY" ;; esac
    printf '%s://%s/%s' "$scheme" "$authority" "$URL_PATH"
}

# -------------------------------------------------------------- process matching

# Print "pid name" for every running process matching a configured name.
matching_processes() {
    local m
    [ -n "$CFG_MATCHERS" ] || return 0
    while IFS= read -r m; do
        [ -n "$m" ] || continue
        pgrep -l -x -- "$m" 2>/dev/null
    done <<EOF
$CFG_MATCHERS
EOF
}

matching_processes_sorted() {
    matching_processes | sort -n -u
}

# "pid name" lines -> "name (pid N), name (pid M)"
describe_processes() {
    printf '%s\n' "$1" | awk '{ printf "%s%s (pid %s)", (NR > 1 ? ", " : ""), $2, $1 }'
}

# ------------------------------------------------------------ repository handling

find_repositories() {
    local dir
    while IFS= read -r dir; do
        if [ -z "$dir" ] || [ ! -d "$dir" ]; then continue; fi
        find -H "$dir" -maxdepth "$CFG_MAX_DEPTH" \
            \( -name .git -print -prune \) -o \
            \( -type d \( -name node_modules -o \( -name '.*' ! -path "$dir" \) \) -prune \) 2>/dev/null
    done <<EOF
$CFG_SOURCES
EOF
}

repositories() {
    find_repositories | sed 's#/\.git$##' | sort -u
}

# ------------------------------------------------------------ repository config
# REPO_CFG holds the remote and git-watchdog entries of one repository
# ("key value" lines), read once per repository.

read_repo_config() {
    REPO_CFG="$(git -C "$1" config --local --get-regexp "^((remote|$STATE_SECTION)\\..*\\.(url|pushurl|key)|$CRED_STATE_SECTION\\..*\\.key|$STATE_SECTION\\.snooze-until)\$" 2>/dev/null)" || REPO_CFG=""
}

# cfg_get VAR KEY - all values of KEY in REPO_CFG, newline separated, into VAR.
cfg_get() {
    local _line _out="" _want="$2"
    while IFS= read -r _line; do
        case "$_line" in
            "$_want "*) _out="$_out${_out:+$NL}${_line#"$_want "}" ;;
        esac
    done <<EOF
$REPO_CFG
EOF
    printf -v "$1" '%s' "$_out"
}

# Names of remotes (and of saved state sections) in REPO_CFG.
cfg_remote_names() {
    local k name
    while IFS= read -r k; do
        k="${k%% *}"
        case "$k" in
            remote.*.url) name="${k#remote.}"; printf '%s\n' "${name%.url}" ;;
            "$STATE_SECTION".*.url) name="${k#"$STATE_SECTION".}"; printf '%s\n' "${name%.url}" ;;
        esac
    done <<EOF
$REPO_CFG
EOF
}

# Names of the remotes in read-only mode (those with a saved original URL).
cfg_masked_names() {
    local k name
    while IFS= read -r k; do
        k="${k%% *}"
        case "$k" in
            "$STATE_SECTION".*.url) name="${k#"$STATE_SECTION".}"; printf '%s\n' "${name%.url}" ;;
        esac
    done <<EOF
$REPO_CFG
EOF
}

# set_values REPO KEY VALUES - make KEY hold exactly VALUES (newline separated).
set_values() {
    local repo="$1" key="$2" v
    case "$3" in
        "") git_unset_all "$repo" "$key" ;;
        *"$NL"*)
            git_unset_all "$repo" "$key" || return 1
            while IFS= read -r v; do
                [ -n "$v" ] || continue
                git_write "$repo" "add $key" config --local --add "$key" "$v" || return 1
            done <<EOF
$3
EOF
            ;;
        *) git_write "$repo" "set $key" config --local --replace-all "$key" "$3" ;;
    esac
}

# ------------------------------------------------------------------ URL masking
# The original URLs saved in [git-watchdog "<remote>"] are masked so they cannot
# simply be read back from .git/config: each byte is XOR-ed with a random
# per-remote key (stored next to them) and hex encoded, prefixed with "gwd1:".
# This is obfuscation against casual discovery, not strong encryption.
# The helpers assign to the variable named by their first argument to avoid
# a subshell per value.

MASK_PREFIX="gwd1:"

new_key() {
    local key
    key="$(od -An -v -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
    [ ${#key} -eq 32 ] || { log ERROR "cannot read /dev/urandom"; return 1; }
    printf '%s' "$key"
}

# xor_hex VAR KEY_HEX DATA_HEX
xor_hex() {
    local _out="" _byte _i=0 _k=0
    while [ "$_i" -lt ${#3} ]; do
        printf -v _byte '%02x' $((16#${3:_i:2} ^ 16#${2:_k:2}))
        _out="$_out$_byte"
        _i=$((_i + 2))
        _k=$(((_k + 2) % ${#2}))
    done
    printf -v "$1" '%s' "$_out"
}

# mask_value VAR KEY TEXT
mask_value() {
    local _hex
    xor_hex _hex "$2" "$(printf '%s' "$3" | od -An -v -tx1 | tr -d ' \n')"
    printf -v "$1" '%s%s' "$MASK_PREFIX" "$_hex"
}

# unmask_value VAR KEY VALUE (values without the prefix are returned as is)
unmask_value() {
    local _hex _esc="" _i=0
    case "$3" in
        "$MASK_PREFIX"*) ;;
        *) printf -v "$1" '%s' "$3"; return 0 ;;
    esac
    xor_hex _hex "$2" "${3#"$MASK_PREFIX"}"
    while [ "$_i" -lt ${#_hex} ]; do
        _esc="$_esc\\x${_hex:_i:2}"
        _i=$((_i + 2))
    done
    printf -v "$1" '%b' "$_esc"
}

# mask_values VAR KEY VALUES - mask every line of VALUES.
mask_values() {
    local _v _m _out=""
    while IFS= read -r _v; do
        [ -n "$_v" ] || continue
        mask_value _m "$2" "$_v"
        _out="$_out${_out:+$NL}$_m"
    done <<EOF
$3
EOF
    printf -v "$1" '%s' "$_out"
}

# saved_get VAR REMOTE url|pushurl - the unmasked original values from REPO_CFG.
saved_get() {
    local _key _vals _v _plain _out=""
    cfg_get _key "$STATE_SECTION.$2.key"
    cfg_get _vals "$STATE_SECTION.$2.$3"
    while IFS= read -r _v; do
        [ -n "$_v" ] || continue
        unmask_value _plain "$_key" "$_v"
        _out="$_out${_out:+$NL}$_plain"
    done <<EOF
$_vals
EOF
    printf -v "$1" '%s' "$_out"
}

# ------------------------------------------------------------ credential helper
# While a remote is in read-only mode with a token, its token-free fetch URL gets
# a section of its own in the repository's config:
#
#   [credential "https://gitlab.com/group/app.git"]
#       helper =
#       helper = /snap/bin/git-watchdog credential
#
# The empty helper drops every helper configured before it (global, keychain),
# so Git neither sends the user's own credentials nor stores the read-only token
# in their keychain (or erases their entry there). "git-watchdog credential get"
# then answers with the token from git-watchdog's config. The section is scoped
# to the full URL, so other projects on the same host (excluded ones) keep the
# user's own credentials.
# A section of the user's with that exact name is saved first, masked like the
# URLs, in [git-watchdog-credential "<URL>"] (key, one "entry" per original
# "name=value" in order, then "saved = present|absent", written last), and put
# back when read-only mode ends. Sections without a saved state are never
# touched: repositories switched to read-only mode by git-watchdog 0.4 or older
# have the token in the remote URL and no credential section of ours.

CRED_WANTED="" # newline separated URLs that need our section (current repository)
HELPER_CMD=""  # cached helper_command

# cred_want URL - note that URL needs our credential section.
cred_want() {
    [ -n "$1" ] || return 0
    case "$NL$CRED_WANTED$NL" in *"$NL$1$NL"*) return 0 ;; esac
    CRED_WANTED="$CRED_WANTED${CRED_WANTED:+$NL}$1"
}

# The command snapd puts on PATH for this snap; never $SNAP/... (a revision directory).
snap_command() {
    printf '%s/bin/%s' "$SNAP_ROOT" "${SNAP_INSTANCE_NAME:-${SNAP_NAME:-git-watchdog}}"
}

# shell_quote TEXT - TEXT as a single-quoted shell word.
shell_quote() {
    local q="'" s="$1"
    printf "'%s'" "${s//$q/$q\\$q$q}"
}

# helper_command - the value of the second "helper" line: this program, by an
# absolute path that survives updates, plus the config file when it is not the
# default one (Git runs the helper without git-watchdog's environment).
helper_command() {
    local prog cfg default safe='^[A-Za-z0-9_./@%+,:=-]+$'
    if [ -z "$HELPER_CMD" ]; then
        if [ -n "${SNAP:-}" ]; then
            prog="$(snap_command)"
            default="${SNAP_USER_COMMON:-$REAL_HOME/snap/git-watchdog/common}/config.yaml"
        else
            prog="$SELF"
            default="$REAL_HOME/.config/git-watchdog/config.yaml"
        fi
        cfg="$CONFIG_FILE"
        case "$cfg" in /*) ;; *) cfg="$PWD/$cfg" ;; esac
        [ "$cfg" = "$default" ] && cfg=""
        # Git runs the value through the shell with the action appended. A value
        # starting with "/" is used as is; anything else needs the "!" form.
        if [[ $prog =~ $safe ]] && { [ -z "$cfg" ] || [[ $cfg =~ $safe ]]; }; then
            HELPER_CMD="$prog credential${cfg:+ --config $cfg}"
        else
            HELPER_CMD="!$(shell_quote "$prog") credential"
            [ -n "$cfg" ] && HELPER_CMD="$HELPER_CMD --config $(shell_quote "$cfg")"
        fi
    fi
    printf '%s' "$HELPER_CMD"
}

# read_cred_config REPO - load the repository's credential.* and
# git-watchdog-credential.* entries, in file order, into CK (key), CV (value)
# and CH (1 when the entry has a value; "useHttpPath" alone has none).
read_cred_config() {
    local rec n=0
    CK=() CV=() CH=()
    while IFS= read -r -d '' rec; do
        case "$rec" in
            *"$NL"*) CK[n]="${rec%%"$NL"*}" CV[n]="${rec#*"$NL"}" CH[n]=1 ;;
            *) CK[n]="$rec" CV[n]="" CH[n]="" ;;
        esac
        n=$((n + 1))
    done < <(git -C "$1" config --local --null --get-regexp "^(credential|$CRED_STATE_SECTION)\\." 2>/dev/null)
}

# cred_indexes SECTION URL - indexes of the SECTION.URL.<name> entries. Plain
# string matching, so dots in URL need no escaping, and the variable name may
# not contain a dot ("…/app.git" never matches the section "…/app.git.bak").
cred_indexes() {
    local i=0 prefix="$1.$2." rest
    while [ "$i" -lt "${#CK[@]}" ]; do
        rest="${CK[i]#"$prefix"}"
        if [ "$rest" != "${CK[i]}" ] && [ -n "$rest" ]; then
            case "$rest" in *.*) ;; *) printf '%s\n' "$i" ;; esac
        fi
        i=$((i + 1))
    done
}

# cred_value VAR URL NAME - value of git-watchdog-credential.URL.NAME (the first one).
cred_value() {
    local _i _out=""
    for _i in $(cred_indexes "$CRED_STATE_SECTION" "$2"); do
        if [ "${CK[_i]}" = "$CRED_STATE_SECTION.$2.$3" ]; then
            _out="${CV[_i]}"
            break
        fi
    done
    printf -v "$1" '%s' "$_out"
}

# URLs that have saved credential state (complete or not), in REPO_CFG.
cfg_cred_urls() {
    local k u
    while IFS= read -r k; do
        k="${k%% *}"
        case "$k" in
            "$CRED_STATE_SECTION".*.key) u="${k#"$CRED_STATE_SECTION".}"; printf '%s\n' "${u%.key}" ;;
        esac
    done <<EOF
$REPO_CFG
EOF
}

# git_remove_section REPO SECTION - remove SECTION; a missing one is fine.
git_remove_section() {
    local out
    [ -n "$DRY_RUN" ] && return 0
    out="$(git -C "$1" config --local --remove-section "$2" 2>&1)" && return 0
    case "$out" in *"no such section"*) return 0 ;; esac
    log ERROR "$1: failed to remove section $2: $out"
    return 1
}

# ensure_cred_section REPO URL - save the user's section once, then make sure ours is current.
ensure_cred_section() {
    local repo="$1" url="$2" saved idx key masked entry n=0 name names=""
    local -a own
    own=()
    for idx in $(cred_indexes credential "$url"); do
        own[n]="$idx"
        n=$((n + 1))
    done
    cred_value saved "$url" saved

    if [ -z "$saved" ]; then
        announce "$repo" "install credential helper for $url${own[0]:+ (saving your own settings for it)}"
        # A key without "saved" is left over from an interrupted run: start over.
        if [ -n "$(cred_indexes "$CRED_STATE_SECTION" "$url")" ]; then
            git_remove_section "$repo" "$CRED_STATE_SECTION.$url" || return 1
        fi
        key="$(new_key)" || return 1
        git_write "$repo" "save credential settings for $url" config --local "$CRED_STATE_SECTION.$url.key" "$key" || return 1
        for idx in ${own[@]+"${own[@]}"}; do
            entry="${CK[idx]#"credential.$url."}"
            [ -n "${CH[idx]}" ] && entry="$entry=${CV[idx]}"
            mask_value masked "$key" "$entry"
            git_write "$repo" "save credential settings for $url" config --local --add "$CRED_STATE_SECTION.$url.entry" "$masked" || return 1
        done
        saved=absent
        [ "$n" -gt 0 ] && saved=present
        # Written last: it marks the saved state as complete.
        git_write "$repo" "save credential settings for $url" config --local "$CRED_STATE_SECTION.$url.saved" "$saved" || return 1
    elif [ "$n" -eq 2 ] && [ "${CK[own[0]]}" = "credential.$url.helper" ] && [ -n "${CH[own[0]]}" ] &&
        [ -z "${CV[own[0]]}" ] && [ "${CK[own[1]]}" = "credential.$url.helper" ] &&
        [ "${CV[own[1]]}" = "$(helper_command)" ]; then
        return 0 # already current
    else
        # The program moved, or someone changed our section while in read-only mode.
        announce "$repo" "refresh credential helper for $url"
        for idx in ${own[@]+"${own[@]}"}; do
            name="${CK[idx]#"credential.$url."}"
            [ "$name" = helper ] && continue
            case "$NL$names$NL" in *"$NL$name$NL"*) ;; *) names="$names${names:+$NL}$name" ;; esac
        done
        [ -n "$names" ] && log WARN "$repo: dropping settings added to the credential section of $url while in read-only mode: $(printf '%s' "$names" | tr '\n' ' ')"
    fi

    if [ "$n" -gt 0 ]; then
        git_remove_section "$repo" "credential.$url" || return 1
    fi
    git_write "$repo" "reset the credential helpers for $url" config --local --add "credential.$url.helper" "" &&
        git_write "$repo" "add the credential helper for $url" config --local --add "credential.$url.helper" "$(helper_command)"
}

# restore_cred_section REPO URL - put the user's own section back, or just remove ours.
restore_cred_section() {
    local repo="$1" url="$2" saved key idx name value
    cred_value saved "$url" saved
    if [ -z "$saved" ]; then
        # Interrupted before our section was written: only the partial state is ours.
        announce "$repo" "drop incomplete saved credential settings for $url"
        git_remove_section "$repo" "$CRED_STATE_SECTION.$url"
        return
    fi
    announce "$repo" "restore credential settings for $url"
    cred_value key "$url" key
    # Every step can be repeated: an interrupted restore is simply done again.
    git_remove_section "$repo" "credential.$url" || return 1
    if [ "$saved" = present ]; then
        for idx in $(cred_indexes "$CRED_STATE_SECTION" "$url"); do
            [ "${CK[idx]}" = "$CRED_STATE_SECTION.$url.entry" ] || continue
            unmask_value value "$key" "${CV[idx]}"
            case "$value" in
                *=*) name="${value%%=*}" value="${value#*=}" ;;
                *) name="$value" value=true ;; # "git config" cannot write a key without a value
            esac
            git_write "$repo" "restore credential settings for $url" config --local --add "credential.$url.$name" "$value" || return 1
        done
    fi
    git_remove_section "$repo" "$CRED_STATE_SECTION.$url"
}

# reconcile_credentials REPO - our section for each URL in CRED_WANTED, the
# user's own settings back everywhere else. Uses REPO_CFG.
reconcile_credentials() {
    local repo="$1" saved_urls url
    saved_urls="$(cfg_cred_urls)"
    [ -n "$CRED_WANTED" ] || [ -n "$saved_urls" ] || return 0
    read_cred_config "$repo"
    while IFS= read -r url; do
        [ -n "$url" ] || continue
        case "$NL$CRED_WANTED$NL" in *"$NL$url$NL"*) continue ;; esac
        restore_cred_section "$repo" "$url"
    done <<EOF
$saved_urls
EOF
    while IFS= read -r url; do
        [ -n "$url" ] && ensure_cred_section "$repo" "$url"
    done <<EOF
$CRED_WANTED
EOF
}

# "git-watchdog credential [--config FILE] get|store|erase": the Git credential
# helper. "get" answers with the read-only token configured for the host Git
# asks about; "store" and "erase" are ignored (the token lives in the config).
cmd_credential() {
    local action="" line protocol="" host=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --config) CONFIG_FILE="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
            *) action="$1"; shift ;;
        esac
    done
    if [ "$action" != get ]; then
        cat >/dev/null
        return 0
    fi
    while IFS= read -r line; do
        [ -n "$line" ] || break
        case "$line" in
            protocol=*) protocol="${line#protocol=}" ;;
            host=*) host="${line#host=}" ;;
        esac
    done
    case "$protocol" in http | https) ;; *) return 0 ;; esac
    [ -n "$host" ] || return 0
    LOG_DISABLED=1 # never write the log from inside Git
    load_config >/dev/null 2>&1 || return 0
    [ -n "$CFG_REMOTES" ] || return 0 # no hosts configured: no tokens
    URL_SCHEME="$protocol" URL_HOST="${host%%:*}" URL_PORT=""
    case "$host" in *:*) URL_PORT="${host#*:}" ;; esac
    remote_config_for && [ -n "$RC_TOKEN" ] || return 0
    printf 'username=%s\npassword=%s\n' "${RC_USER:-oauth2}" "$RC_TOKEN"
}

# ----------------------------------------------------------------- reconciling

# announce REPO ACTION - log an action, or what would be done in dry-run mode.
announce() {
    CHANGES=$((CHANGES + 1))
    if [ -n "$DRY_RUN" ]; then
        log DRY-RUN "$1: would $2"
    else
        log INFO "$1: $2"
    fi
}

# mask_remote REPO NAME URLS PUSHURLS RO_URL
mask_remote() {
    local repo="$1" name="$2" urls="$3" pushes="$4" ro_url="$5" key saved_urls saved_pushes
    cfg_get key "$STATE_SECTION.$name.key"
    [ -n "$key" ] || key="$(new_key)" || return 1
    mask_values saved_urls "$key" "$urls"
    mask_values saved_pushes "$key" "$pushes"
    announce "$repo" "switch remote '$name' to read-only mode${ro_url:+ ($ro_url)}"
    # The saved url marks the remote as read-only, so it is written after the
    # key and the saved pushurl: an interrupted run is simply retried.
    set_values "$repo" "$STATE_SECTION.$name.key" "$key" &&
        set_values "$repo" "$STATE_SECTION.$name.pushurl" "$saved_pushes" &&
        set_values "$repo" "$STATE_SECTION.$name.url" "$saved_urls" &&
        set_values "$repo" "remote.$name.url" "${ro_url:-$urls}" &&
        set_values "$repo" "remote.$name.pushurl" "$BLOCKED_PUSH_URL"
}

# revert_remote REPO NAME
revert_remote() {
    local repo="$1" name="$2" urls pushes
    saved_get urls "$name" url
    saved_get pushes "$name" pushurl
    if [ -z "$urls" ]; then
        log WARN "$repo: saved state of remote '$name' has no URL; leaving it untouched"
        return 1
    fi
    announce "$repo" "restore remote '$name'"
    set_values "$repo" "remote.$name.url" "$urls" &&
        set_values "$repo" "remote.$name.pushurl" "$pushes" &&
        git_write "$repo" "remove saved state of remote '$name'" config --local --remove-section "$STATE_SECTION.$name"
}

# A remote renamed while in read-only mode ("git remote rename") keeps pushing
# disabled but its saved state stays behind under the old name. Move the state
# to the new name when that is unambiguous. Sets ADOPTED to the old name.
adopt_renamed_remote() {
    local repo="$1" names="$2" name saved urls pushes orphans="" renamed=""
    ADOPTED=""
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        cfg_get saved "$STATE_SECTION.$name.url"
        cfg_get urls "remote.$name.url"
        cfg_get pushes "remote.$name.pushurl"
        if [ -n "$saved" ] && [ -z "$urls" ]; then
            orphans="$orphans${orphans:+$NL}$name"
        elif [ -z "$saved" ] && [ "$pushes" = "$BLOCKED_PUSH_URL" ]; then
            renamed="$renamed${renamed:+$NL}$name"
        fi
    done <<EOF
$names
EOF
    [ -n "$renamed" ] || return 0
    case "$orphans$renamed" in
        *"$NL"*) ;;
        *)
            if [ -n "$orphans" ]; then
                announce "$repo" "move saved state of remote '$orphans' to its new name '$renamed'"
                git_write "$repo" "move saved state of remote '$orphans' to '$renamed'" \
                    config --local --rename-section "$STATE_SECTION.$orphans" "$STATE_SECTION.$renamed" &&
                    ADOPTED="$orphans"
                return
            fi
            ;;
    esac
    log WARN "$repo: remote(s) $(printf '%s' "$renamed" | tr '\n' ' ')have pushing disabled by git-watchdog but no saved original URL; leaving them untouched"
}

# reconcile_remote REPO NAME ACTIVE(1|"") - bring one remote to the wanted state.
reconcile_remote() {
    local repo="$1" name="$2" active="$3" masked="" urls pushes original="" ro_url="" wanted=""
    # A saved original url means the remote is in read-only mode.
    cfg_get original "$STATE_SECTION.$name.url"
    [ -n "$original" ] && masked=1
    cfg_get urls "remote.$name.url"
    cfg_get pushes "remote.$name.pushurl"
    if [ -n "$masked" ]; then
        saved_get original "$name" url
    else
        original="$urls"
    fi

    if [ -n "$active" ] && [ -n "$original" ] && parse_url "${original%%"$NL"*}" && remote_config_for && ! is_excluded; then
        wanted="$original"
        if [ -n "$RC_TOKEN" ]; then
            ro_url="$(read_only_url)"
            wanted="$ro_url"
        fi
    fi

    if [ -n "$masked" ]; then
        if [ -z "$urls" ]; then
            announce "$repo" "drop saved state of removed remote '$name'"
            git_write "$repo" "drop saved state of remote '$name'" config --local --remove-section "$STATE_SECTION.$name"
        elif [ -z "$wanted" ]; then
            revert_remote "$repo" "$name"
        else
            cred_want "$ro_url"
            if [ "$urls" != "$wanted" ] || [ "$pushes" != "$BLOCKED_PUSH_URL" ]; then
                # Already read-only, but the config changed (or the remote still has
                # the token in its URL, as git-watchdog 0.4 and older wrote it).
                announce "$repo" "refresh read-only settings of remote '$name'${ro_url:+ ($ro_url)}"
                set_values "$repo" "remote.$name.url" "$wanted" &&
                    set_values "$repo" "remote.$name.pushurl" "$BLOCKED_PUSH_URL"
            fi
        fi
    elif [ "$pushes" = "$BLOCKED_PUSH_URL" ]; then
        return 0 # renamed while read-only, without a unique saved state (warned)
    elif [ -n "$wanted" ]; then
        cred_want "$ro_url"
        mask_remote "$repo" "$name" "$urls" "$pushes" "$ro_url"
    fi
}

# reconcile_repository REPO ACTIVE(1|"")
reconcile_repository() {
    local repo="$1" active="$2" names name snooze now
    CRED_WANTED=""
    read_repo_config "$repo"
    [ -n "$REPO_CFG" ] || return 0

    # A snoozed repository keeps its original remotes until the snooze ends.
    cfg_get snooze "$SNOOZE_KEY"
    if [ -n "$snooze" ]; then
        now="$(date +%s)"
        case "$snooze" in *[!0-9]*) snooze=0 ;; esac
        if [ -n "$active" ] && [ "$snooze" -gt "$now" ]; then
            log DEBUG "$repo: snoozed for $((snooze - now))s more"
            if [ -z "$SNOOZE_NEXT" ] || [ "$snooze" -lt "$SNOOZE_NEXT" ]; then SNOOZE_NEXT="$snooze"; fi
            active=""
        else
            announce "$repo" "end the snooze"
            git_unset_all "$repo" "$SNOOZE_KEY"
        fi
    fi
    names="$(cfg_remote_names | sort -u)"

    adopt_renamed_remote "$repo" "$names"
    if [ -n "$ADOPTED" ] && [ -z "$DRY_RUN" ]; then
        read_repo_config "$repo"
        names="$(cfg_remote_names | sort -u)"
    fi

    while IFS= read -r name; do
        [ -n "$name" ] || continue
        [ "$name" = "$ADOPTED" ] && continue # dry-run: the state was not moved
        reconcile_remote "$repo" "$name" "$active"
    done <<EOF
$names
EOF
    # After the remotes, so pushing is blocked first; a failure is retried next time.
    reconcile_credentials "$repo"
}

# reconcile ACTIVE(1|"") - bring every repository to the wanted state.
reconcile() {
    local active="$1" repo count=0
    CHANGES=0 ERRORS=0 SNOOZE_NEXT=""
    while IFS= read -r repo; do
        [ -n "$repo" ] || continue
        reconcile_repository "$repo" "$active"
        count=$((count + 1))
    done <<EOF
$(repositories)
EOF
    REPO_COUNT="$count"
    log DEBUG "checked $count repositories (read-only mode: ${active:+active}${active:-inactive})"
}

# One summary line for the last reconcile.
report_reconcile() {
    local repos="$REPO_COUNT repositories checked" changes="$CHANGES changes" hint
    [ "$REPO_COUNT" -eq 1 ] && repos="1 repository checked"
    [ "$CHANGES" -eq 1 ] && changes="1 change"
    if [ "$ERRORS" -gt 0 ]; then
        hint="run again with -v for details"
        [ -n "$ECHO_LOG" ] && hint="see the log lines above"
        report error "Remotes" "$ERRORS error(s), $hint" "($repos)"
    elif [ "$CHANGES" -eq 0 ]; then
        report ok "Remotes" "nothing to change" "($repos)"
    elif [ -n "$DRY_RUN" ]; then
        report dry "Remotes" "would apply $changes" "($repos)"
    else
        report ok "Remotes" "applied $changes" "($repos)"
    fi
}

# List remotes currently in read-only mode: "repo<TAB>remote".
list_masked() {
    local repo name
    while IFS= read -r repo; do
        [ -n "$repo" ] || continue
        git -C "$repo" config --local --get-regexp "^$STATE_SECTION\\..*\\.url\$" 2>/dev/null |
            while IFS=' ' read -r name _; do
                name="${name#"$STATE_SECTION".}"
                printf '%s\t%s\n' "$repo" "${name%.url}"
            done
    done <<EOF
$(repositories)
EOF
}

# ------------------------------------------------------------------------ daemon

daemon_pid() {
    local pid
    [ -d "$LOCK_DIR" ] && [ -O "$LOCK_DIR" ] || return 1
    pid="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
    case "$pid" in '' | *[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    ps -p "$pid" -o command= 2>/dev/null | grep -q 'git-watchdog' || return 1
    printf '%s\n' "$pid"
}

acquire_lock() {
    for _ in 1 2; do
        if (umask 077 && mkdir "$LOCK_DIR") 2>/dev/null; then
            printf '%s\n' "$$" >"$LOCK_DIR/pid"
            return 0
        fi
        if daemon_pid >/dev/null; then
            return 1
        fi
        [ -O "$LOCK_DIR" ] || die "lock directory $LOCK_DIR is not owned by you"
        rm -rf "$LOCK_DIR" # stale lock
    done
    return 1
}

release_lock() {
    if [ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ]; then
        rm -rf "$LOCK_DIR"
    fi
}

cmd_daemon() {
    local procs active last_state="unset" last_scan=0 now sleeper pid
    if ! acquire_lock; then
        pid="$(daemon_pid)"
        if [ -z "$pid" ] || ! daemon_is_stale; then
            printf 'git-watchdog: daemon already running (pid %s)\n' "$pid"
            return 0
        fi
        log INFO "daemon (pid $pid) is older than $SELF; replacing it"
        if ! { stop_daemon "$pid" && acquire_lock; }; then
            die "cannot replace the outdated daemon (pid $pid)"
        fi
    fi
    trap 'kill "$sleeper" 2>/dev/null; release_lock; log INFO "daemon stopped (pid $$)"; exit 0' TERM INT HUP
    trap 'release_lock' EXIT
    rotate_log
    log INFO "daemon started (pid $$, version $VERSION${DRY_RUN:+, dry-run})"
    [ -z "$DRY_RUN" ] && refresh_completion
    load_config || log WARN "no config at $CONFIG_FILE; run 'git watchdog init'"

    while :; do
        procs="$(matching_processes_sorted)"
        active=""
        [ -n "$procs" ] && active=1
        now="$(date +%s)"
        if [ "$active" != "$last_state" ]; then
            if [ -n "$active" ]; then
                log INFO "read-only mode ACTIVE, triggered by: $(describe_processes "$procs")"
            elif [ "$last_state" != "unset" ]; then
                log INFO "read-only mode INACTIVE, no matching processes running"
            fi
        fi
        if [ "$active" != "$last_state" ] || [ $((now - last_scan)) -ge "$CFG_RESCAN_INTERVAL" ] ||
            { [ -n "$SNOOZE_NEXT" ] && [ "$now" -ge "$SNOOZE_NEXT" ]; }; then
            rotate_log
            load_config >/dev/null 2>&1
            reconcile "$active"
            last_scan="$now"
            last_state="$active"
        fi
        # Updated or removed underneath us: restart with the new version, or quit.
        snap_follow_refresh
        if [ ! -f "$SELF" ]; then
            log INFO "$SELF was removed; daemon stopped (pid $$)"
            exit 0
        elif daemon_is_stale; then
            log INFO "$SELF was updated; restarting the daemon"
            release_lock
            trap - EXIT TERM INT HUP
            exec "$SELF" ${DRY_RUN:+--dry-run} daemon
        fi
        sleep "$CFG_CHECK_INTERVAL" &
        sleeper=$!
        wait "$sleeper"
    done
}

# A daemon is stale when the program was installed or changed after it started
# (git pull, snap refresh, or a snap reinstalled while its old daemon kept
# running). The lock's pid file is written when the daemon starts.
daemon_is_stale() {
    [ "$SELF" -nt "$LOCK_DIR/pid" ]
}

# After a snap refresh the old revision stays mounted, so $SELF never changes
# for a running daemon. Follow /snap/<name>/current instead: when it points to
# a new revision, restart into it with the snap environment moved along.
snap_follow_refresh() {
    local name old new_rev new
    [ -n "${SNAP:-}" ] && [ -n "${SNAP_REVISION:-}" ] || return 0
    name="${SNAP_INSTANCE_NAME:-${SNAP_NAME:-git-watchdog}}"
    new_rev="$(readlink "$SNAP_ROOT/$name/current" 2>/dev/null)" || return 0
    [ -n "$new_rev" ] && [ "$new_rev" != "$SNAP_REVISION" ] || return 0
    old="$SNAP"
    new="$SNAP_ROOT/$name/$new_rev"
    [ -f "$new/bin/git-watchdog" ] || return 0
    log INFO "snap refreshed from revision $SNAP_REVISION to $new_rev; restarting the daemon"
    PATH="${PATH//$old/$new}"
    GIT_EXEC_PATH="${GIT_EXEC_PATH//$old/$new}"
    LD_LIBRARY_PATH="${LD_LIBRARY_PATH//$old/$new}"
    SNAP_USER_DATA="${SNAP_USER_DATA%/*}/$new_rev"
    SNAP="$new"
    SNAP_REVISION="$new_rev"
    export PATH GIT_EXEC_PATH LD_LIBRARY_PATH SNAP_USER_DATA SNAP SNAP_REVISION
    release_lock
    trap - EXIT TERM INT HUP
    exec "$new/bin/git-watchdog" ${DRY_RUN:+--dry-run} daemon
}

# stop_daemon PID - terminate the daemon and wait for it to exit.
stop_daemon() {
    local i
    kill "$1" 2>/dev/null || return 1
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        kill -0 "$1" 2>/dev/null || return 0
        sleep 0.2
    done
    return 1
}

start_daemon() {
    local pid i
    if pid="$(daemon_pid)"; then
        if ! daemon_is_stale; then
            printf '%s\n' "$pid"
            return 0
        fi
        log INFO "daemon (pid $pid) is older than $SELF; restarting it"
        stop_daemon "$pid" || { log ERROR "cannot stop the outdated daemon (pid $pid)"; return 1; }
    fi
    nohup "$SELF" ${DRY_RUN:+--dry-run} daemon </dev/null >/dev/null 2>&1 &
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if pid="$(daemon_pid)"; then
            printf '%s\n' "$pid"
            return 0
        fi
        sleep 0.2
    done
    return 1
}

cmd_start() {
    local pid
    if pid="$(daemon_pid)" && ! daemon_is_stale; then
        report ok "Daemon" "already running (pid $pid)"
        return 0
    fi
    pid="$(start_daemon)" || die "failed to start the daemon, $(log_hint)"
    report ok "Daemon" "started (pid $pid)"
}

cmd_stop() {
    local pid
    if ! pid="$(daemon_pid)"; then
        report ok "Daemon" "not running"
        return 0
    fi
    if [ -n "$DRY_RUN" ]; then
        report dry "Daemon" "would stop (pid $pid)"
        return 0
    fi
    stop_daemon "$pid" || die "could not stop the daemon (pid $pid)"
    report ok "Daemon" "stopped (pid $pid)"
}

# ------------------------------------------------------------------------ commands

cmd_status() {
    local pid procs p n repo name count=0 masked=""
    ui_header status
    load_config
    if [ -z "$CFG_LOADED" ]; then
        report error "Config" "$(tilde "$CONFIG_FILE")" "(not found)"
        add_step "Create the config:" "git watchdog init"
        print_steps
        return 1
    fi
    if [ -z "$DRY_RUN" ]; then
        pid="$(start_daemon)" || pid=""
    else
        pid="$(daemon_pid)" || pid=""
    fi
    procs="$(matching_processes_sorted)"

    # ACTIVE is the protection doing its job, but pushing is blocked: a warning, not an error.
    if [ -n "$procs" ]; then
        report warn "Read-only" "ACTIVE" "(pushing is blocked)"
        while IFS=' ' read -r p n; do
            report_more "triggered by $n (pid $p)"
        done <<EOF
$procs
EOF
    else
        report ok "Read-only" "inactive" "(no matching processes running)"
    fi
    if [ -n "$pid" ]; then
        report ok "Daemon" "running (pid $pid)"
    elif [ -n "$DRY_RUN" ]; then
        report dry "Daemon" "not running" "(not started in dry-run mode)"
    else
        report error "Daemon" "failed to start, $(log_hint)"
        add_step "See why the daemon did not start:" "git watchdog logs"
    fi
    report ok "Config" "$(tilde "$CONFIG_FILE")"
    report ok "Log" "$(log_location)"

    if [ -n "$VERBOSE" ]; then
        masked="$(list_masked)"
        [ -n "$masked" ] && count="$(printf '%s\n' "$masked" | wc -l | tr -d ' ')"
        case "$count" in
            0) report ok "Remotes" "none in read-only mode" ;;
            1) report ok "Remotes" "1 in read-only mode" ;;
            *) report ok "Remotes" "$count in read-only mode" ;;
        esac
        while IFS="$TAB" read -r repo name; do
            [ -n "$repo" ] && report_more "$(tilde "$repo") ($name)"
        done <<EOF
$masked
EOF
    fi
    print_steps
}

cmd_sync() {
    local procs active=""
    load_config || die "no config at $CONFIG_FILE; run 'git watchdog init' first"
    ui_header sync
    ECHO_LOG=1
    procs="$(matching_processes_sorted)"
    if [ -n "$procs" ]; then
        active=1
        log INFO "read-only mode ACTIVE, triggered by: $(describe_processes "$procs")"
    else
        log INFO "read-only mode inactive, no matching processes running"
    fi
    reconcile "$active"
    printf '\n'
    report_reconcile
}

cmd_revert() {
    local pid
    load_config || die "no config at $CONFIG_FILE; run 'git watchdog init' first"
    ui_header revert
    if pid="$(daemon_pid)" && [ -n "$(matching_processes)" ]; then
        {
            report warn "Daemon" "running (pid $pid), it re-applies read-only mode while matching processes run"
            report_more "run 'git watchdog stop' first to keep the original remotes"
            printf '\n'
        } >&2
    fi
    ECHO_LOG=1
    reconcile ""
    printf '\n'
    report_reconcile
}

# ------------------------------------------------------------------------ snooze
# "git watchdog snooze [seconds]" allows pushing from the current repository
# for a while, without stopping the watched process. The user confirms it in a
# desktop dialog, which an agent running commands in a terminal cannot answer;
# on purpose there is no option to skip it. The snooze is kept in the
# repository's own config (git-watchdog.snooze-until, a Unix time), so the
# daemon leaves the repository alone until then. A watcher left running in the
# background on the user's terminal re-applies read-only mode as soon as it
# sees a push (an "update by push" reflog entry of a remote-tracking branch),
# or when the time runs out, and says so in that terminal.

SNOOZE_DEFAULT=60
SNOOZE_MAX=3600
DIALOG_TIMEOUT=30
SNOOZE_KEY="$STATE_SECTION.snooze-until"
SNOOZE_NEXT="" # earliest end of a snooze seen by the last reconcile (daemon)

has_display() { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }

# dialog_tool - print the dialog program to ask for confirmation with.
dialog_tool() {
    if has_display; then
        if have zenity; then printf 'zenity'; return 0; fi
        if have kdialog; then printf 'kdialog'; return 0; fi
    fi
    # xmessage is plain X11 (XWayland on Wayland), a last resort on the host.
    if [ -n "${DISPLAY:-}" ] && have xmessage; then printf 'xmessage'; return 0; fi
    if [ "$(uname -s 2>/dev/null)" = Darwin ] && have osascript; then
        printf 'osascript'
        return 0
    fi
    return 1
}

# run_dialog COMMAND... - run a dialog program. In the snap, zenity needs the
# command chain the gnome extension gives its own apps: the GPU wrapper (which
# also provides libraries such as libX11), then the desktop launcher. The CLI
# app does not run through it, so it is used here, for the dialog only.
run_dialog() {
    local launcher wrapper
    launcher="${SNAP:-}/snap/command-chain/desktop-launch"
    if [ -n "${SNAP:-}" ] && [ -x "$launcher" ]; then
        set -- "$launcher" "$@"
        for wrapper in "$SNAP"/snap/command-chain/gpu-*-wrapper; do
            [ -x "$wrapper" ] && set -- "$wrapper" "$@"
        done
        # The launcher keeps an inherited value, e.g. from a terminal that is
        # itself a snap, and would then use (and fail to rewrite) that snap's cache.
        local GDK_PIXBUF_MODULE_FILE="${SNAP_USER_COMMON:-$REAL_HOME/snap/git-watchdog/common}/.cache/gdk-pixbuf-loaders.cache"
        export GDK_PIXBUF_MODULE_FILE
    fi
    "$@"
}

# confirm_dialog TOOL TEXT - ask the user; returns 0 when they chose "Allow",
# 1 for Cancel (the default button) or no answer within DIALOG_TIMEOUT, and 2
# when the dialog could not be shown, with its error output in DIALOG_ERROR.
DIALOG_ERROR=""
confirm_dialog() {
    local tool="$1" text="$2" err rc
    DIALOG_ERROR=""
    case "$tool" in
        zenity)
            err="$(run_dialog zenity --question --title=git-watchdog --no-markup --text="$text" \
                --ok-label=Allow --cancel-label=Cancel --default-cancel \
                --timeout="$DIALOG_TIMEOUT" 2>&1 >/dev/null)"
            rc=$?
            case "$rc" in 0) return 0 ;; 1 | 5) return 1 ;; esac # 5: timeout
            ;;
        kdialog)
            # kdialog has no timeout of its own.
            set -- kdialog --title git-watchdog --warningyesno "$text" --yes-label Allow --no-label Cancel
            have timeout && set -- timeout "$DIALOG_TIMEOUT" "$@"
            err="$("$@" 2>&1 >/dev/null)"
            rc=$?
            case "$rc" in 0) return 0 ;; 1 | 124) return 1 ;; esac # 124: timeout
            ;;
        xmessage)
            # Buttons exit with 101/102; a timeout exits with 0, an error with 1.
            err="$(xmessage -title git-watchdog -center -buttons Cancel:102,Allow:101 \
                -default Cancel -timeout "$DIALOG_TIMEOUT" "$text" 2>&1 >/dev/null)"
            rc=$?
            case "$rc" in 101) return 0 ;; 0 | 102) return 1 ;; esac
            ;;
        osascript)
            # The text is passed as an argument, never as AppleScript source.
            err="$(osascript -e 'on run argv' \
                -e 'display dialog (item 1 of argv) with title "git-watchdog" buttons {"Cancel", "Allow"} default button "Cancel" cancel button "Cancel" with icon caution giving up after ((item 2 of argv) as integer)' \
                -e 'end run' "$text" "$DIALOG_TIMEOUT" 2>&1)"
            rc=$?
            case "$rc:$err" in
                0:*"button returned:Allow"*"gave up:false"*) return 0 ;;
                0:* | *"(-128)"*) return 1 ;; # gave up, or Cancel ("User canceled")
            esac
            ;;
        *) err="unknown dialog program" rc=2 ;;
    esac
    DIALOG_ERROR="$tool exited with status $rc${err:+: $err}"
    return 2
}

# Remote-tracking branches and their commits: "ref objectname" lines.
tracking_refs() {
    git -C "$1" for-each-ref --format='%(refname) %(objectname)' refs/remotes 2>/dev/null
}

# pushed_ref REPO BEFORE - print a remote-tracking branch that a push changed
# since BEFORE (a tracking_refs snapshot), e.g. "origin/main".
pushed_ref() {
    local ref obj
    while IFS=' ' read -r ref obj; do
        [ -n "$ref" ] || continue
        case "$NL$2$NL" in *"$NL$ref $obj$NL"*) continue ;; esac
        if [ "$(git -C "$1" reflog show -n 1 --format=%gs "$ref" -- 2>/dev/null)" = "update by push" ]; then
            printf '%s' "${ref#refs/remotes/}"
            return 0
        fi
    done <<EOF
$(tracking_refs "$1")
EOF
    return 1
}

# snooze_end REPO MESSAGE [REF] - drop the snooze and re-apply read-only mode
# (when a watched process still runs), then tell the user on stderr. "@REF@"
# in MESSAGE stands for REF, which is highlighted like the repository.
snooze_end() {
    local repo="$1" msg="$2" shown="$2" where b="" h="" r="" active=""
    if [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
        b=$'\033[1m' h=$'\033[36m' r=$'\033[0m'
    fi
    msg="${msg//@REF@/${3:-}}"
    shown="${shown//@REF@/$h${3:-}$r}"
    where="$h$(tilde "$repo")$r"
    git_unset_all "$repo" "$SNOOZE_KEY"
    [ -n "$(matching_processes)" ] && active=1
    ERRORS=0
    reconcile_repository "$repo" "$active"
    if [ "$ERRORS" -gt 0 ]; then
        log ERROR "$repo: could not re-apply read-only mode after the snooze"
        printf '\n%sgit-watchdog:%s %s, but read-only mode could not be re-applied to %s; run "git watchdog sync"\n' "$b" "$r" "$shown" "$where" >&2
    elif [ -n "$active" ]; then
        log INFO "$repo: $msg, read-only mode re-applied"
        printf '\n%sgit-watchdog:%s %s, read-only mode re-applied to %s\n' "$b" "$r" "$shown" "$where" >&2
    else
        log INFO "$repo: $msg, no watched process running"
        printf '\n%sgit-watchdog:%s %s in %s (no watched process is running)\n' "$b" "$r" "$shown" "$where" >&2
    fi
}

# snooze_watch REPO UNTIL BEFORE SECONDS - wait for a push or the end of the snooze.
snooze_watch() {
    local repo="$1" until="$2" before="$3" ref current
    # Keep going when the terminal closes; a TERM still re-applies read-only mode.
    trap '' HUP INT
    trap 'snooze_end "$repo" "snooze stopped"; exit 0' TERM
    while [ "$(date +%s)" -lt "$until" ]; do
        sleep 1
        current="$(git -C "$repo" config --local --get "$SNOOZE_KEY" 2>/dev/null)"
        [ "$current" = "$until" ] || exit 0 # ended or replaced by another snooze
        if ref="$(pushed_ref "$repo" "$before")"; then
            snooze_end "$repo" "push to @REF@ detected" "$ref"
            exit 0
        fi
    done
    snooze_end "$repo" "snooze of ${4}s ended without a push"
}

cmd_snooze() {
    local secs="${1:-$SNOOZE_DEFAULT}" repo names name tool text start until count
    case "$secs" in '' | *[!0-9]*) die "snooze: expected a number of seconds, got '$secs'" ;; esac
    if [ "$secs" -lt 1 ] || [ "$secs" -gt "$SNOOZE_MAX" ]; then
        die "snooze: the duration must be between 1 and $SNOOZE_MAX seconds"
    fi
    repo="$(git rev-parse --show-toplevel 2>/dev/null)" || die "snooze: not inside a Git working tree"
    load_config || die "no config at $CONFIG_FILE; run 'git watchdog init' first"
    ui_header snooze

    read_repo_config "$repo"
    names="$(cfg_masked_names | sort -u)"
    if [ -z "$names" ]; then
        report ok "Read-only" "inactive for $(tilde "$repo")" "(pushing works as usual)"
        return 0
    fi
    count="$(printf '%s\n' "$names" | wc -l | tr -d ' ')"
    if [ -n "$DRY_RUN" ]; then
        report dry "Snooze" "would ask for confirmation, then allow pushing from $(tilde "$repo") for ${secs}s"
        report_more "($count remote(s) restored until the first push or the end of the snooze)"
        return 0
    fi

    tool="$(dialog_tool)" || {
        report error "Snooze" "refused: no desktop dialog to confirm it"
        report_more "needs zenity, kdialog or xmessage in a graphical session, or osascript on macOS"
        return 1
    }
    text="Allow git push for $secs seconds?"
    report warn "Confirm" "answer the desktop dialog" "(cancels in ${DIALOG_TIMEOUT}s)"
    confirm_dialog "$tool" "$text"
    case $? in
        0) ;;
        1)
            log INFO "$repo: snooze not confirmed"
            report error "Snooze" "cancelled" "(read-only mode stays active)"
            return 1
            ;;
        *)
            log ERROR "$repo: the snooze dialog could not be shown: $DIALOG_ERROR"
            report error "Snooze" "the $tool dialog could not be shown" "(read-only mode stays active)"
            printf '%s\n' "$DIALOG_ERROR" | grep -v '^[[:space:]]*$' | tail -n 3 | while IFS= read -r line; do
                report_more "$line"
            done
            return 1
            ;;
    esac

    # The snooze is written first, so the daemon does not mask the remotes again.
    start="$(date +%s)"
    until=$((start + secs))
    git_write "$repo" "set $SNOOZE_KEY" config --local "$SNOOZE_KEY" "$until" ||
        die "could not snooze, $(log_hint)"
    log INFO "$repo: snooze for ${secs}s confirmed in $tool"
    ERRORS=0
    while IFS= read -r name; do
        [ -n "$name" ] && revert_remote "$repo" "$name"
    done <<EOF
$names
EOF
    # Bring back the user's own credential settings too, so pushing over HTTPS
    # uses their credentials rather than the read-only token.
    CRED_WANTED=""
    reconcile_credentials "$repo"
    if [ "$ERRORS" -gt 0 ]; then
        snooze_end "$repo" "snooze failed" 2>/dev/null
        die "could not restore the original remotes, $(log_hint)"
    fi
    report ok "Snooze" "pushing allowed from $(tilde "$repo") for ${secs}s"
    report_more "read-only mode will be re-applied after the first push"

    # The watcher reports on stderr only; with stdout closed, a pipe such as
    # "git watchdog snooze | cat" does not wait for it.
    snooze_watch "$repo" "$until" "$(tracking_refs "$repo")" "$secs" </dev/null >/dev/null &
}

# ---------------------------------------------------------- test environment
# "git watchdog create-test-environment" (hidden from the help, for developers)
# sets up a sandbox to try changes by hand, with the script or the snap:
# throwaway repositories whose remotes are local bare repositories (so pushes
# and fetches never reach the network), a config of its own, and a fake
# monitored process.
# It lives under $HOME because a snap cannot see the host's /tmp.

TEST_ENV_DIR="$REAL_HOME/git-watchdog-test-environment"
TEST_ENV_TOKEN="not-a-real-token"

# test_env_repo NAME URL [FETCH_URL] - a repository whose remote URL (and the
# read-only fetch URL, when given) lead to a local bare repository.
test_env_repo() {
    local url="$2" ro_url="${3:-}" repo="$TEST_ENV_DIR/test-repos/$1" bare="$TEST_ENV_DIR/remotes/$1.git"
    git init -q --bare "$bare" &&
        git init -q "$repo" &&
        git -C "$repo" remote add origin "$url" &&
        git -C "$repo" config --add "url.$bare.insteadOf" "$url" &&
        { [ -z "$ro_url" ] || git -C "$repo" config --add "url.$bare.insteadOf" "$ro_url"; } &&
        git -C "$repo" -c user.name=git-watchdog -c user.email=git-watchdog@localhost \
            commit -q --allow-empty -m "initial commit" &&
        git -C "$repo" push -q origin HEAD:refs/heads/main 2>/dev/null &&
        git -C "$repo" fetch -q origin 2>/dev/null
}

cmd_create_test_environment() {
    local dir="$TEST_ENV_DIR" agent program
    [ -e "$dir" ] && die "$(tilde "$dir") already exists; stop its daemon and remove it first (see its README)"
    ui_header create-test-environment
    if [ -n "$DRY_RUN" ]; then
        report dry "Test env" "would create $(tilde "$dir")"
        return 0
    fi
    mkdir -p "$dir/test-repos" "$dir/remotes" "$dir/run" || die "cannot create $dir"

    if ! { test_env_repo app git@gitlab.com:demo/app.git https://gitlab.com/demo/app.git &&
        test_env_repo tool https://git.example.com/demo/tool.git &&
        test_env_repo excluded git@gitlab.com:demo/excluded.git; }; then
        die "could not create the test repositories in $dir"
    fi
    report ok "Repos" "$(tilde "$dir")/test-repos/{app,tool,excluded}" "(remotes are local bare repositories)"

    (umask 077 && cat >"$dir/config.yaml") <<EOF
# git-watchdog test environment, see README
source-directories:
  - $dir/test-repos

process-name-matchers:
  - fake-monitored-.*            # Linux shows only the first 15 characters of a process name

check-interval: 1
rescan-interval: 10

remote:
  gitlab.com:                   # app: token-free HTTPS URL + credential helper, pushing blocked
    read-only-token: $TEST_ENV_TOKEN
    exclude:
      - demo/excluded           # excluded: left alone
  git.example.com:              # tool: no token, pushing blocked, fetch URL kept
EOF
    report ok "Config" "$(tilde "$dir")/config.yaml"

    # Linux names a script's process after the file, cut to 15 characters
    # ("fake-monitored-"), hence the pattern in the config. A script rather
    # than a copy of sleep, which may not run outside the snap. macOS names a
    # script's process after its interpreter, so there the script runs a copy
    # of sleep (named "fake-monitored-p", cut to 16 characters).
    agent="$dir/fake-monitored-process"
    if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
        # shellcheck disable=SC2016 # expanded when the script runs
        mkdir -p "$dir/bin" && cp "$(command -v sleep)" "$dir/bin/fake-monitored-process" &&
            printf '#!/bin/sh\n# Stands in for an AI agent: the test config watches processes named "fake-monitored-.*".\nexec "$(dirname "$0")/bin/fake-monitored-process" 31536000\n' >"$agent"
    else
        printf '#!/bin/sh\n# Stands in for an AI agent: the test config watches processes named "fake-monitored-.*".\nwhile :; do sleep 1; done\n' >"$agent"
    fi && chmod 755 "$agent"
    report ok "Fake process" "$(tilde "$agent")"

    program="$SELF"
    [ -n "${SNAP:-}" ] && program="$(snap_command)"
    cat >"$dir/env.sh" <<EOF
# Source this file to point git-watchdog at the test environment:
#   . $(tilde "$dir")/env.sh
export GIT_WATCHDOG_CONFIG="$dir/config.yaml"
export GIT_WATCHDOG_RUN_DIR="$dir/run"
TEST_ENV="$dir"
# The git-watchdog that created this environment; change it to test another one.
git-watchdog-test() { "$program" "\$@"; }
EOF
    cat >"$dir/README" <<EOF
git-watchdog test environment

Use it in this shell (sets git-watchdog-test and TEST_ENV):
  . $(tilde "$dir")/env.sh

Start the fake monitored process (read-only mode on), and stop it again:
  "\$TEST_ENV/fake-monitored-process" &
  kill %1

A repository to try things in, and the test environment's status and log:
  cd "\$TEST_ENV/test-repos/app"
  git-watchdog-test status -v
  cat "\$TEST_ENV/run/git-watchdog-\$(id -u).log"

Repositories (each remote is a local bare repository under remotes/):
  app        gitlab.com, token-free HTTPS URL and git-watchdog credential
             helper while active, pushing blocked
  tool       git.example.com, no token: pushing blocked, fetch URL kept
  excluded   excluded in the config, never changed

Clean up:
  git-watchdog-test stop; pkill -f fake-monitored-process; rm -rf "\$TEST_ENV"
EOF
    report ok "Shell setup" "$(tilde "$dir")/env.sh"
    add_step "Use the test environment in this shell (git-watchdog-test runs $(tilde "$program")):" ". $(tilde "$dir")/env.sh"
    add_step "Start the fake monitored process and see read-only mode:" "\"\$TEST_ENV/fake-monitored-process\" & git-watchdog-test status -v"
    add_step "More commands and how to clean up:" "cat $(tilde "$dir")/README"
    print_steps
}

completion_script() {
    cat <<'EOF'
# bash completion for git-watchdog                              -*- shell-script -*-
# Installed by "git watchdog init". bash-completion loads it on demand, both for
# "git-watchdog ..." and, through Git's completion, for "git watchdog ...".

__git_watchdog_words() {
    local prev="$1"
    case "$prev" in
        init)
            if command -v git-watchdog >/dev/null 2>&1; then git-watchdog __hosts 2>/dev/null
            else git watchdog __hosts 2>/dev/null; fi ;;
        status) echo "--verbose --dry-run" ;;
        uninstall) echo "--remove-config --dry-run" ;;
        logs) echo "-f" ;;
        snooze) echo "60 300 600" ;;
        *) echo "status start stop restart daemon sync revert snooze init uninstall check logs completion create-test-environment help version --dry-run --verbose --help --version" ;;
    esac
}

# Called by git's own completion for "git watchdog ...".
_git_watchdog() {
    local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}" words
    # Git turns "git watchdog --help" into "git help watchdog" (a man page),
    # so only offer --help for "git-watchdog"; "git watchdog help" works.
    words="$(__git_watchdog_words "$prev")"
    words="${words/ --help/}"
    if declare -F __gitcomp >/dev/null 2>&1; then
        __gitcomp "$words"
    else
        # shellcheck disable=SC2207 # mapfile is not available in bash 3.2
        COMPREPLY=($(compgen -W "$words" -- "$cur"))
    fi
}

_git_watchdog_cmd() {
    local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}"
    # shellcheck disable=SC2207 # mapfile is not available in bash 3.2
    COMPREPLY=($(compgen -W "$(__git_watchdog_words "$prev")" -- "$cur"))
}

complete -F _git_watchdog_cmd git-watchdog git-watchdog.sh
EOF
}

# Hosts for completion: configured hosts plus hosts of the current repository's remotes.
cmd_hosts() {
    local key _t _u url
    load_config >/dev/null 2>&1
    {
        printf '%s\n' "$CFG_REMOTES" | while IFS="$TAB" read -r key _t _u; do
            [ -n "$key" ] && printf '%s\n' "$key"
        done
        git config --get-regexp '^remote\..*\.url$' 2>/dev/null | while IFS=' ' read -r _ url; do
            parse_url "$url" && printf '%s\n' "$URL_HOST"
        done
    } | sort -u
}

# shown_path PATH - PATH as seen from outside the snap (for the log files).
shown_path() {
    case "$1" in
        "$LOG_FILE"*) printf '%s%s' "$LOG_FILE_SHOWN" "${1#"$LOG_FILE"}" ;;
        *) printf '%s' "$1" ;;
    esac
}

# log_location - the log path, or under snap (where reading it needs sudo)
# how to view it instead.
log_location() {
    if [ "$LOG_FILE_SHOWN" != "$LOG_FILE" ]; then
        printf 'use %sgit watchdog logs%s to view the log' "$C_DIM" "$C_RESET"
    else
        tilde "$LOG_FILE"
    fi
}

# log_hint - "see <log>", for error messages.
log_hint() {
    if [ "$LOG_FILE_SHOWN" != "$LOG_FILE" ]; then
        log_location
    else
        printf 'see %s' "$(tilde "$LOG_FILE")"
    fi
}

# Show a path under the home directory as ~/...
tilde() {
    case "$1" in
        "$REAL_HOME"/*) printf '%s/%s' "~" "${1#"$REAL_HOME"/}" ;;
        *) printf '%s' "$1" ;;
    esac
}

# Keeps the completion file that init wrote in step with this version, so an
# upgrade (e.g. a snap refresh) brings new commands to <TAB>. Leaves links and
# files that init did not write alone.
refresh_completion() {
    local file="$COMPLETION_DIR/git-watchdog" content
    [ -n "${SNAP:-}" ] && file="${SNAP_USER_COMMON:-$REAL_HOME/snap/git-watchdog/common}/git-watchdog.bash"
    [ -f "$file" ] && [ ! -L "$file" ] && grep -q 'Installed by "git watchdog init"' "$file" 2>/dev/null || return 0
    content="$(completion_script)"
    [ "$(cat "$file")" = "$content" ] && return 0
    if install_file "$content" "$file" 644; then
        log INFO "updated the bash completion in $file"
    else
        log WARN "could not update the bash completion in $file"
    fi
}

install_file() { # install_file <content> <path> <mode>
    local content="$1" path="$2" mode="$3" tmp
    tmp="$(mktemp "$(dirname "$path")/.gwd.XXXXXX")" || return 1
    printf '%s\n' "$content" >"$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$path"
}

# ---------------------------------------------------------------- terminal output

# Symbols and colors for human-facing output. Colors only on a terminal and
# unless NO_COLOR is set; ASCII symbols when the locale is not UTF-8.
ui_setup() {
    case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
        *UTF-8* | *utf-8* | *UTF8* | *utf8*) SYM_OK='✓' SYM_WARN='!' SYM_ERR='✗' SYM_DRY='○' ;;
        *) SYM_OK='+' SYM_WARN='!' SYM_ERR='x' SYM_DRY='-' ;;
    esac
    C_OK="" C_WARN="" C_ERR="" C_DIM="" C_BOLD="" C_CMD="" C_RESET=""
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
        C_OK=$'\033[32m' C_WARN=$'\033[33m' C_ERR=$'\033[31m' C_DIM=$'\033[2m'
        C_BOLD=$'\033[1m' C_CMD=$'\033[36m' C_RESET=$'\033[0m'
    fi
    NEXT_STEPS=""
}

# report ok|warn|error|dry LABEL TEXT [DETAIL] - one aligned result line.
report() {
    local sym color
    case "$1" in
        ok) sym="$SYM_OK" color="$C_OK" ;;
        warn) sym="$SYM_WARN" color="$C_WARN" ;;
        error) sym="$SYM_ERR" color="$C_ERR" ;;
        *) sym="$SYM_DRY" color="$C_DIM" ;;
    esac
    printf '  %s%s%s %-12s %s' "$color" "$sym" "$C_RESET" "$2" "$3"
    [ -n "${4:-}" ] && printf ' %s%s%s' "$C_DIM" "$4" "$C_RESET"
    printf '\n'
}

# report_more TEXT - a continuation line, aligned with the text of report.
report_more() {
    printf '%17s%s\n' "" "$1"
}

# ui_header COMMAND - the title line of a command's output.
ui_header() {
    printf '%sgit-watchdog %s%s%s\n\n' "$C_BOLD" "$1" "$C_RESET" "${DRY_RUN:+ ${C_DIM}(dry run, nothing is changed)${C_RESET}}"
}

# add_step TEXT [COMMAND] - remember a follow-up step for the user.
add_step() {
    NEXT_STEPS="$NEXT_STEPS$1$TAB${2:-}$NL"
}

print_steps() {
    local text cmd n=0
    [ -n "$NEXT_STEPS" ] || return 0
    printf '\n%sNext steps%s\n' "$C_BOLD" "$C_RESET"
    while IFS="$TAB" read -r text cmd; do
        [ -n "$text" ] || continue
        n=$((n + 1))
        printf '  %s%d.%s %s\n' "$C_BOLD" "$n" "$C_RESET" "$text"
        [ -n "$cmd" ] && printf '     %s%s%s\n' "$C_CMD" "$cmd" "$C_RESET"
    done <<EOF
$NEXT_STEPS
EOF
}

cmd_init() {
    local host="$1" token="" existing completion_file="$COMPLETION_DIR/git-watchdog" autostart link_cmd pid

    # Ask for the token first, so the summary below is not interrupted.
    if [ -n "$host" ]; then
        case "$host" in *[[:space:]/]* | *:*:*) die "invalid host '$host' (expected e.g. gitlab.com or git.example.com:8443)" ;; esac
        if [ -n "${GIT_WATCHDOG_TOKEN+x}" ]; then
            token="$GIT_WATCHDOG_TOKEN"
        elif [ -t 0 ]; then
            printf 'Read-only token for %s (hidden; leave empty to only block pushes): ' "$host" >&2
            IFS= read -rs token
            printf '\n\n' >&2
        else
            IFS= read -r token
        fi
    fi

    ui_header init

    # main() already stopped if a required tool is missing.
    report ok "Tools" "all required tools are installed"

    # 1. Config file (owner-only; it holds tokens).
    if [ -f "$CONFIG_FILE" ]; then
        [ -z "$DRY_RUN" ] && chmod 700 "$CONFIG_DIR" 2>/dev/null && chmod 600 "$CONFIG_FILE" 2>/dev/null
        report ok "Config" "$(tilde "$CONFIG_FILE")" "(exists)"
    elif [ -n "$DRY_RUN" ]; then
        report dry "Config" "would create $(tilde "$CONFIG_FILE")"
    else
        (umask 077 && mkdir -p "$CONFIG_DIR") || die "cannot create $CONFIG_DIR"
        install_file "$(default_config)" "$CONFIG_FILE" 600 || die "cannot write $CONFIG_FILE"
        report ok "Config" "$(tilde "$CONFIG_FILE")" "(created)"
    fi

    # 2. Remote host with its read-only token.
    if [ -n "$host" ]; then
        if [ -n "$DRY_RUN" ]; then
            report dry "Remote" "would save the read-only token of $host"
        else
            GWD_TOKEN="$token" config_set_token "$host" || die "failed to update $CONFIG_FILE"
            if [ -n "$token" ]; then
                report ok "Remote" "$host" "(read-only token saved)"
            else
                report warn "Remote" "$host" "(no token: pushing is blocked, fetch URLs stay unchanged)"
            fi
        fi
    fi

    # 3. Bash completion. The snap ships "git-watchdog <TAB>" through snapd's
    #    completer. "git watchdog <TAB>" needs the file in the bash-completion
    #    dir, which the snap may not write: it keeps a copy in its own data dir
    #    (removed with the snap) and asks the user to link it.
    if [ -n "${SNAP:-}" ]; then
        completion_file="${SNAP_USER_COMMON:-$REAL_HOME/snap/git-watchdog/common}/git-watchdog.bash"
        link_cmd="mkdir -p $(tilde "$COMPLETION_DIR") && ln -sf $(tilde "$completion_file") $(tilde "$COMPLETION_DIR")/git-watchdog"
        if [ -n "$DRY_RUN" ]; then
            report dry "Completion" "would write $(tilde "$completion_file")"
        elif mkdir -p "$(dirname "$completion_file")" && install_file "$(completion_script)" "$completion_file" 644; then
            report ok "Completion" "git-watchdog <TAB>" "(provided by the snap)"
            if [ "$(readlink "$COMPLETION_DIR/git-watchdog" 2>/dev/null)" = "$completion_file" ]; then
                report ok "Completion" "git watchdog <TAB>" "(linked)"
            else
                report warn "Completion" "git watchdog <TAB>" "(needs one command, see next steps)"
                add_step 'Enable "git watchdog <TAB>" completion (the snap may not do it):' "$link_cmd"
            fi
        else
            report error "Completion" "could not write $(tilde "$completion_file")"
        fi
    elif [ -n "$DRY_RUN" ]; then
        report dry "Completion" "would install $(tilde "$COMPLETION_DIR")/git-watchdog"
    elif mkdir -p "$COMPLETION_DIR" && install_file "$(completion_script)" "$COMPLETION_DIR/git-watchdog" 644; then
        report ok "Completion" "$(tilde "$COMPLETION_DIR")/git-watchdog"
    else
        report error "Completion" "could not install $(tilde "$COMPLETION_DIR")/git-watchdog"
    fi

    # 4. Git extension ("git watchdog" needs git-watchdog on PATH).
    existing="$(command -v git-watchdog 2>/dev/null)"
    [ -n "${SNAP:-}" ] && existing="/snap/bin/git-watchdog"
    if [ -n "$existing" ]; then
        report ok "Git command" "git watchdog" "($(tilde "$existing"))"
    elif [ -n "$DRY_RUN" ]; then
        report dry "Git command" "would link $(tilde "$BIN_DIR")/git-watchdog to $(tilde "$SELF")"
    elif mkdir -p "$BIN_DIR" && ln -sf "$SELF" "$BIN_DIR/git-watchdog"; then
        case ":$PATH:" in
            *":$BIN_DIR:"*) report ok "Git command" "git watchdog" "($(tilde "$BIN_DIR")/git-watchdog)" ;;
            *)
                report warn "Git command" "git watchdog" "($(tilde "$BIN_DIR") is not on PATH)"
                add_step "Add $(tilde "$BIN_DIR") to PATH so that \"git watchdog\" works, e.g. in ~/.bashrc:" \
                    "export PATH=\"\$HOME/${BIN_DIR#"$REAL_HOME"/}:\$PATH\""
                ;;
        esac
    else
        report error "Git command" "could not link $(tilde "$BIN_DIR")/git-watchdog"
    fi

    # 5. Snap: start the daemon at desktop login.
    if [ -n "${SNAP:-}" ]; then
        autostart="$(snap_autostart_file)"
        if [ -n "$DRY_RUN" ]; then
            report dry "Autostart" "would write $(tilde "$autostart")"
        elif mkdir -p "$(dirname "$autostart")" && install_file "$(snap_autostart_entry)" "$autostart" 644; then
            report ok "Autostart" "the daemon starts when you log in"
        else
            report error "Autostart" "could not write $(tilde "$autostart")" "(the daemon starts with \"git watchdog\" only)"
        fi
        # Start it now too, so it runs without logging out and in.
        if [ -n "$DRY_RUN" ]; then
            report dry "Daemon" "would start the daemon"
        elif pid="$(start_daemon)"; then
            report ok "Daemon" "running (pid $pid)"
        else
            report error "Daemon" "could not start, $(log_hint)"
        fi
    fi

    add_step "Review the config (source directories, process names, hosts):" "$(tilde "$CONFIG_FILE")"
    [ -z "$host" ] && add_step "Add a host and its read-only token:" "git watchdog init gitlab.com"
    if [ -n "${SNAP:-}" ]; then
        add_step "See its status:" "git watchdog"
    else
        add_step "Start the daemon and see its status:" "git watchdog"
    fi
    print_steps
}

# The snap starts its daemon at desktop login from this file (see snapcraft.yaml).
snap_autostart_file() {
    printf '%s/.config/autostart/git-watchdog-daemon.desktop' "${SNAP_USER_DATA:-$REAL_HOME/snap/git-watchdog/current}"
}

snap_autostart_entry() {
    cat <<'EOF'
[Desktop Entry]
Type=Application
Name=git-watchdog
Comment=Read-only Git remotes while selected processes run
Exec=git-watchdog.daemon
NoDisplay=true
X-GNOME-Autostart-enabled=true
EOF
}

# Undo everything init and the daemon did: stop the daemon, restore all remotes,
# remove the git command link, the completion, the log and the lock. The config (with its tokens) is kept unless --remove-config.
cmd_uninstall() {
    local remove_config="" pid link file label
    case "$1" in
        --remove-config) remove_config=1 ;;
        "") ;;
        *) die "unknown option for uninstall: $1 (expected --remove-config)" ;;
    esac
    ui_header uninstall

    # 1. Daemon (a service manager may restart it, e.g. a systemd unit).
    if pid="$(daemon_pid)"; then
        cmd_stop
        if [ -z "$DRY_RUN" ]; then
            sleep 1
            if daemon_pid >/dev/null; then
                die "the daemon was started again (pid $(daemon_pid)), probably by a service manager; disable that and run uninstall again"
            fi
        fi
    else
        report ok "Daemon" "not running"
    fi

    # 2. Remotes (the log lines of each change only with -v; the log is removed below).
    if load_config; then
        [ -n "$VERBOSE" ] && ECHO_LOG=1
        reconcile ""
        report_reconcile
        ECHO_LOG=""
    else
        report ok "Remotes" "nothing to restore" "(no config)"
    fi

    # 3. Files created by init and the daemon.
    link="$BIN_DIR/git-watchdog"
    for file in "$link" "$COMPLETION_DIR/git-watchdog" \
        "${SNAP_USER_COMMON:-$REAL_HOME/snap/git-watchdog/common}/git-watchdog.bash" \
        "$(snap_autostart_file)" \
        "$LOG_FILE" "$LOG_FILE.1"; do
        [ -e "$file" ] || [ -L "$file" ] || continue
        case "$file" in
            "$link") label="Git command" ;;
            *.desktop) label="Autostart" ;;
            "$LOG_FILE"*) label="Log" ;;
            *) label="Completion" ;;
        esac
        # Only remove a git-watchdog link, never another tool of the same name.
        if [ "$file" = "$link" ] && { [ ! -L "$link" ] || ! readlink "$link" | grep -q 'git-watchdog'; }; then
            report warn "$label" "kept $(tilde "$link")" "(not a link to git-watchdog)"
            continue
        fi
        if [ -n "$DRY_RUN" ]; then
            report dry "$label" "would remove $(tilde "$(shown_path "$file")")"
        elif rm -f "$file"; then
            report ok "$label" "removed $(tilde "$(shown_path "$file")")"
        else
            report error "$label" "could not remove $(tilde "$(shown_path "$file")")"
        fi
    done
    if [ -d "$LOCK_DIR" ] && [ -O "$LOCK_DIR" ] && ! daemon_pid >/dev/null; then
        if [ -n "$DRY_RUN" ]; then report dry "Lock" "would remove $LOCK_DIR"; else rm -rf "$LOCK_DIR"; fi
    fi

    # 4. The snap may not touch ~/.local; the user created the completion link.
    if [ -n "${SNAP:-}" ] && [ -L "$COMPLETION_DIR/git-watchdog" ]; then
        report warn "Completion" "kept $(tilde "$COMPLETION_DIR")/git-watchdog" "(the snap may not remove it)"
        add_step "Remove the completion link:" "rm $(tilde "$COMPLETION_DIR")/git-watchdog"
    fi

    # 5. Config, only on request.
    if [ -z "$remove_config" ]; then
        [ -f "$CONFIG_FILE" ] && report ok "Config" "kept $(tilde "$CONFIG_FILE")" "(use --remove-config to remove it)"
    elif [ -f "$CONFIG_FILE" ]; then
        if [ -n "$DRY_RUN" ]; then
            report dry "Config" "would remove $(tilde "$CONFIG_FILE")"
        elif rm -f "$CONFIG_FILE"; then
            rmdir "$CONFIG_DIR" 2>/dev/null
            report ok "Config" "removed $(tilde "$CONFIG_FILE")"
        else
            report error "Config" "could not remove $(tilde "$CONFIG_FILE")"
        fi
    fi

    [ -n "${SNAP:-}" ] && add_step "Remove the snap itself:" "sudo snap remove git-watchdog"
    print_steps
}

cmd_logs() {
    if [ ! -f "$LOG_FILE" ]; then
        [ "$LOG_FILE_SHOWN" != "$LOG_FILE" ] && die "no log file yet"
        die "no log file at $LOG_FILE yet"
    fi
    if [ "$1" = "-f" ]; then
        tail -n 50 -f "$LOG_FILE"
    else
        tail -n 50 "$LOG_FILE"
    fi
}

usage() {
    cat <<EOF
git-watchdog $VERSION - read-only Git remotes while selected processes run

Usage: git watchdog [--dry-run] [command] [args]

Commands:
  status [-v]      Start the daemon if needed and show whether read-only mode is
                   active and which processes caused it (default command).
                   -v also lists the remotes currently in read-only mode.
  init [host]      Create the config, install bash completion and the git command.
                   With a host (e.g. gitlab.com), ask for its read-only token and
                   save it (or read it from \$GIT_WATCHDOG_TOKEN / stdin).
  start | stop | restart
                   Control the background daemon.
  daemon           Run the daemon in the foreground (for service managers).
  sync             Apply the wanted state once and exit.
  revert           Restore the original remotes of all repositories now.
  snooze [seconds]
                   Allow pushing from the current repository for a while
                   (default 60 seconds), after you confirm it in a desktop
                   dialog. Read-only mode is re-applied after the first push.
  check            Show which required tools are installed (every other
                   command checks this itself and stops if one is missing).
  uninstall [--remove-config]
                   Stop the daemon, restore all remotes and remove what init
                   installed. The config is kept unless --remove-config is given.
  logs [-f]        Show (or follow) the log file.
  completion       Print the bash completion script.
  help | version

Options:
  --dry-run        Only report what would change; nothing is modified.
                   Without a command, runs "sync" in dry-run mode.
  -v, --verbose    More detail (status).

Files:
  config  $CONFIG_FILE
  log     $(log_location)
EOF
}

main() {
    local cmd="" args="" a
    local -a rest
    # Called by Git as a credential helper: no UI, nothing but the protocol on stdout.
    if [ "${1:-}" = credential ]; then
        shift
        cmd_credential "$@"
        return 0
    fi
    rest=()
    for a in "$@"; do
        case "$a" in
            --dry-run | -n) DRY_RUN=1 ;;
            -v | --verbose) VERBOSE=1 ;;
            -h | --help) cmd="help" ;;
            -V | --version) cmd="version" ;;
            *) rest[${#rest[@]}]="$a" ;;
        esac
    done
    if [ -z "$cmd" ]; then
        cmd="${rest[0]:-}"
        [ ${#rest[@]} -gt 0 ] && rest=("${rest[@]:1}")
    fi
    if [ -z "$cmd" ]; then
        if [ -n "$DRY_RUN" ]; then cmd="sync"; else cmd="status"; fi
    fi
    args="${rest[0]:-}"

    case "$cmd" in
        help) usage; return 0 ;;
        version) printf 'git-watchdog %s\n' "$VERSION"; return 0 ;;
        completion) completion_script; return 0 ;;
    esac
    ui_setup
    case "$cmd" in
        check) cmd_check; return $? ;;
    esac
    require_tools
    reset_config
    case "$cmd" in
        status) cmd_status ;;
        start) cmd_start ;;
        stop) cmd_stop ;;
        restart) cmd_stop && cmd_start ;;
        daemon | run) cmd_daemon ;;
        sync) cmd_sync ;;
        revert) cmd_revert ;;
        snooze) cmd_snooze "$args" ;;
        init) cmd_init "$args" ;;
        uninstall) cmd_uninstall "$args" ;;
        logs | log) cmd_logs "$args" ;;
        __hosts) cmd_hosts ;;
        __default-config) default_config ;;
        create-test-environment) cmd_create_test_environment ;;
        *) printf 'git-watchdog: unknown command %s\n\n' "$cmd" >&2; usage >&2; return 2 ;;
    esac
}

main "$@"
