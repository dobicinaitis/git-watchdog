#!/usr/bin/env bash
# Self-contained tests for git-watchdog. Everything happens inside a temporary
# directory (fake HOME, throwaway repositories, private log/lock dir); no real
# repository or user config is touched and nothing talks to the network.
#
# Usage: tests/run-tests.sh

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/git-watchdog.sh"
PASS=0
FAIL=0
TOKEN="glpat-SECRET-test-token-123"
FAKE_PROC="gwd-fake-agent"

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
check() { # check <description> <command...>
    local d="$1"; shift
    if "$@"; then ok "$d"; else fail "$d"; fi
}
eq() { # eq <description> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected [$2] got [$3]"; fi
}

setup() {
    T="$(mktemp -d "${TMPDIR:-/tmp}/gwd-test.XXXXXX")"
    export HOME="$T/home"
    export GIT_WATCHDOG_RUN_DIR="$T/run"
    export GIT_CONFIG_NOSYSTEM=1
    unset XDG_CONFIG_HOME GIT_WATCHDOG_CONFIG GIT_WATCHDOG_TOKEN SNAP SNAP_REAL_HOME
    mkdir -p "$HOME/src" "$GIT_WATCHDOG_RUN_DIR" "$T/bin"
    # Hide any installed git-watchdog (e.g. the snap) so init behaves as on a clean machine.
    local dir clean_path=""
    local IFS=:
    for dir in $PATH; do
        [ -e "$dir/git-watchdog" ] || clean_path="$clean_path${clean_path:+:}$dir"
    done
    unset IFS
    export PATH="$T/bin:$clean_path"
    # The fake agent is a copy of sleep, so its process name is FAKE_PROC.
    # Multi-call binaries (e.g. uutils coreutils) refuse to run under another
    # name; a script works there instead, since Linux names it after the file.
    cp "$(command -v sleep)" "$T/bin/$FAKE_PROC"
    if ! "$T/bin/$FAKE_PROC" 0 2>/dev/null; then
        printf '#!/bin/sh\nwhile :; do sleep 1; done\n' >"$T/bin/$FAKE_PROC"
    fi
    chmod +x "$T/bin/$FAKE_PROC"
    CFG="$HOME/.config/git-watchdog/config.yaml"
    LOG="$GIT_WATCHDOG_RUN_DIR/git-watchdog-$(id -u).log"

    # A global credential helper (like a keychain) that logs every call.
    git config --global credential.helper "!f() { echo \"\$1\" >>'$T/global-helper.log'; [ \"\$1\" = get ] && printf 'username=me\\npassword=global\\n'; }; f"

    mkrepo "$HOME/src/app" origin git@gitlab.com:group/app.git
    git -C "$HOME/src/app" remote add github https://github.com/someone/app.git
    # An excluded project (group/project) on the same host, over HTTPS.
    git -C "$HOME/src/app" remote add mirror https://gitlab.com/group/project.git
    # The user's own settings for the read-only URL, and a section with a similar name.
    git -C "$HOME/src/app" config --add "credential.https://gitlab.com/group/app.git.helper" ""
    git -C "$HOME/src/app" config --add "credential.https://gitlab.com/group/app.git.helper" "store --file '$T/my creds'"
    git -C "$HOME/src/app" config --add "credential.https://gitlab.com/group/app.git.username" "the-username"
    git -C "$HOME/src/app" config --add "credential.https://gitlab.com/group/app.git.bak.username" "similar"
    mkrepo "$HOME/src/nested/deeper/lib" origin ssh://git@gitlab.com/group/sub/lib.git
    git -C "$HOME/src/nested/deeper/lib" config --add remote.origin.pushurl git@gitlab.com:group/sub/lib.git
    # A host-level section of the user's: never saved or changed.
    git -C "$HOME/src/nested/deeper/lib" config --add "credential.https://gitlab.com.helper" "cache"
    mkrepo "$HOME/src/excluded" origin git@gitlab.com:group/project.git
    mkrepo "$HOME/src/other" origin https://git.example.com:8443/team/tool.git
    mkrepo "$HOME/src/.hidden/repo" origin git@gitlab.com:group/hidden.git
}

mkrepo() {
    mkdir -p "$1"
    git init -q "$1"
    git -C "$1" remote add "$2" "$3"
}

snapshot() { # all config lines of every test repo
    local r
    for r in "$HOME/src/app" "$HOME/src/nested/deeper/lib" "$HOME/src/excluded" "$HOME/src/other" "$HOME/src/.hidden/repo"; do
        printf '== %s\n' "$r"
        git -C "$r" config --local --list | grep -E '^(remote|git-watchdog|credential|git-watchdog-credential)\.' | sort
    done
}

gwd() { "$SCRIPT" "$@"; }

# Ask bash-completion + Git's completion what "git watchdog <word><TAB>" offers.
complete_git_watchdog() {
    bash --norc -c '
        source /usr/share/bash-completion/bash_completion
        _comp_load git 2>/dev/null || _completion_loader git
        COMP_WORDS=(git watchdog "$1"); COMP_CWORD=2
        COMP_LINE="git watchdog $1"; COMP_POINT=${#COMP_LINE}
        __git_wrap__git_main 2>/dev/null || _git
        echo ${COMPREPLY[*]}' _ "$1"
}
url() { git -C "$1" config --get-all "remote.$2.url"; }
pushurl() { git -C "$1" config --get-all "remote.$2.pushurl"; }
# The local credential helpers for a URL, as "|value|value|".
helpers() { printf '|'; git -C "$1" config --local --get-all "credential.$2.helper" | tr '\n' '|'; }
# The password Git gets for a URL (from any helper), without prompting.
fill() { printf 'url=%s\n\n' "$2" | GIT_TERMINAL_PROMPT=0 git -C "$1" credential fill 2>/dev/null | sed -n 's/^password=//p'; }
# The user's own [credential "https://gitlab.com/group/app.git"] entries, in order.
own_section() { git -C "$1" config --local --list | grep -F 'credential.https://gitlab.com/group/app.git.' | grep -vF '.git.bak.'; }
# Redirections apply left to right: 2>/dev/null first also hides "No such file".
global_calls() { tr '\n' ' ' 2>/dev/null <"$T/global-helper.log"; }

start_fake() { "$T/bin/$FAKE_PROC" 300 & FAKE_PID=$!; sleep 0.3; }
stop_fake() { kill "$FAKE_PID" 2>/dev/null; wait "$FAKE_PID" 2>/dev/null; }

run_suite() {
    local before out
    setup

    # --- repository files
    eq "config.example.yaml starts with the default config" "$(gwd __default-config)" \
        "$(head -n "$(gwd __default-config | wc -l)" "$ROOT/config.example.yaml")"

    # --- tool check and init
    check "check reports all tools present" eval "gwd check >/dev/null"
    check "check lists each tool" eval "grep -q '^  . git  *[^ ]' <<<\"\$(gwd check)\""
    check "status without config fails" eval "! gwd status >/dev/null"
    check "status without config suggests init" eval "grep -q 'git watchdog init' <<<\"\$(gwd status)\""
    printf '# user bashrc\n' >"$HOME/.bashrc"
    local bashrc_before
    bashrc_before="$(cat "$HOME/.bashrc")"
    out="$(printf '%s\n' "$TOKEN" | gwd init gitlab.com)"
    check "init creates config" test -f "$CFG"
    eq "config is owner-only" "600" "$(stat -c %a "$CFG" 2>/dev/null || stat -f %Lp "$CFG")"
    check "init installs completion" test -f "$HOME/.local/share/bash-completion/completions/git-watchdog"
    check "init links git extension" test -L "$HOME/.local/bin/git-watchdog"
    check "init output does not echo the token" sh -c "! printf '%s' \"\$1\" | grep -q '$TOKEN'" _ "$out"
    local completion="$HOME/.local/share/bash-completion/completions/git-watchdog"
    GIT_WATCHDOG_TOKEN="" gwd init git.example.com:8443 >/dev/null
    eq "init leaves .bashrc alone" "$bashrc_before" "$(cat "$HOME/.bashrc")"
    if [ -f /usr/share/bash-completion/bash_completion ] && [ -f /usr/share/bash-completion/completions/git ]; then
        eq "git watchdog <TAB> completes via bash-completion" "status start stop" "$(complete_git_watchdog st)"
    fi
    # Inside the snap the completion lives in the snap's data dir.
    # The snap init also starts the daemon; give it a config whose agent is not
    # running, so it leaves the test repositories alone.
    local snap_init_out snap_cfg="$HOME/snap/git-watchdog/common/config.yaml"
    mkdir -p "$(dirname "$snap_cfg")"
    gwd __default-config | sed -e "s#- \$HOME\$#- \$HOME/src#" -e "s#^  - claude\$#  - $FAKE_PROC#" -e "/^  - claude-desktop\$/d" >"$snap_cfg"
    snap_init_out="$(SNAP=/snap/git-watchdog/x1 SNAP_USER_COMMON="$HOME/snap/git-watchdog/common" SNAP_USER_DATA="$HOME/snap/git-watchdog/x1" gwd init)"
    check "snap init writes the autostart entry" grep -q '^Exec=git-watchdog.daemon$' "$HOME/snap/git-watchdog/x1/.config/autostart/git-watchdog-daemon.desktop"
    check "snap init writes completion to its data dir" test -f "$HOME/snap/git-watchdog/common/git-watchdog.bash"
    check "snap init keeps its config in its data dir" grep -q "Config .*~/snap/git-watchdog/common/config.yaml" <<<"$snap_init_out"
    eq "snap init leaves .bashrc alone" "$bashrc_before" "$(cat "$HOME/.bashrc")"
    local snap_pid
    snap_pid="$(cat "$GIT_WATCHDOG_RUN_DIR/git-watchdog-$(id -u).lock/pid" 2>/dev/null)"
    check "snap init starts the daemon" sh -c "kill -0 '$snap_pid' 2>/dev/null"
    check "snap init reports the running daemon" grep -q "Daemon .*running (pid $snap_pid)" <<<"$snap_init_out"
    gwd stop >/dev/null
    check "snap init --dry-run does not start the daemon" eval "SNAP=/snap/git-watchdog/x1 SNAP_USER_COMMON='$HOME/snap/git-watchdog/common' SNAP_USER_DATA='$HOME/snap/git-watchdog/x1' gwd init --dry-run > '$T/init.out'; grep -q 'would start the daemon' '$T/init.out' && ! test -d '$GIT_WATCHDOG_RUN_DIR/git-watchdog-$(id -u).lock'"
    local link_cmd
    link_cmd="$(grep '^ *mkdir -p .* && ln -sf ' <<<"$snap_init_out")"
    check "snap init prints the completion link command" test -n "$link_cmd"
    rm -rf "$HOME/.local/share/bash-completion"
    eval "$link_cmd"
    check "the printed command creates the completion dir and link" test -L "$completion"
    check "the link points at the snap's completion" grep -q '_git_watchdog' "$completion"
    gwd init >/dev/null # back to the regular completion file
    rm -rf "$HOME/snap"
    GIT_WATCHDOG_TOKEN="new-token" gwd init git.example.com:8443 >/dev/null
    eq "init updates an existing host token once" "1" "$(grep -c 'new-token' "$CFG")"

    # Use the fake agent process and the test source dir.
    local tmp="$T/cfg"
    sed -e "s#- \$HOME\$#- \$HOME/src#" -e "s#^  - claude\$#  - $FAKE_PROC#" -e "/^  - claude-desktop\$/d" "$CFG" >"$tmp"
    cat >>"$tmp" <<EOF
check-interval: 1
EOF
    cp "$tmp" "$CFG"
    # Add an exclude for group/project under gitlab.com (block style).
    awk '{print} /^  gitlab.com:$/ {print "    exclude:"; print "      - group/project"}' "$CFG" >"$tmp" && cp "$tmp" "$CFG"
    grep -q 'exclude:' "$CFG" || fail "exclude inserted" "$(cat "$CFG")"
    cp "$CFG" "$T/cfg.full"

    # --- inactive: nothing changes
    local app_url="https://gitlab.com/group/app.git" app_before
    before="$(snapshot)"
    app_before="$(own_section "$HOME/src/app")"
    gwd sync >/dev/null
    eq "sync without matching process changes nothing" "$before" "$(snapshot)"

    # --- dry run while active
    start_fake
    out="$(gwd --dry-run)"
    eq "dry-run changes nothing" "$before" "$(snapshot)"
    check "dry-run reports planned changes" grep -q 'would' <<<"$out"
    check "dry-run reports the credential helper" grep -q 'would install credential helper for https://gitlab.com/group/app.git' <<<"$out"

    # --- active: mask
    gwd sync >/dev/null
    eq "gitlab remote gets the token-free read-only URL" "$app_url" "$(url "$HOME/src/app" origin)"
    check "gitlab remote push disabled" grep -q '^git-watchdog-read-only://' <<<"$(pushurl "$HOME/src/app" origin)"
    eq "unconfigured host untouched" "https://github.com/someone/app.git" "$(url "$HOME/src/app" github)"
    eq "ssh:// URL converted" "https://gitlab.com/group/sub/lib.git" "$(url "$HOME/src/nested/deeper/lib" origin)"
    eq "excluded project untouched" "git@gitlab.com:group/project.git" "$(url "$HOME/src/excluded" origin)"
    eq "host:port keeps its port" "https://git.example.com:8443/team/tool.git" "$(url "$HOME/src/other" origin)"
    eq "hidden directories are skipped" "git@gitlab.com:group/hidden.git" "$(url "$HOME/src/.hidden/repo" origin)"
    check "saved original URL is masked" grep -q '^gwd1:[0-9a-f]*$' <<<"$(git -C "$HOME/src/app" config git-watchdog.origin.url)"
    check "original URL is not readable in .git/config" sh -c "! grep -q 'git@gitlab.com' '$HOME/src/app/.git/config'"
    check "saved pushurl is masked" sh -c "! grep -q 'git@gitlab.com' '$HOME/src/nested/deeper/lib/.git/config'"
    local masked_snapshot
    masked_snapshot="$(snapshot)"
    gwd sync >/dev/null
    eq "second sync is idempotent" "$masked_snapshot" "$(snapshot)"
    check "sync summary reports nothing to change" eval "grep -q 'Remotes .*nothing to change' <<<\"\$(gwd sync)\""
    out="$(gwd status -v --dry-run)"
    check "status shows ACTIVE" grep -q 'Read-only .*ACTIVE' <<<"$out"
    check "status names process and pid" grep -q "triggered by $FAKE_PROC (pid $FAKE_PID)" <<<"$out"
    check "status -v lists masked remotes" grep -q "src/app (origin)" <<<"$out"
    check "git push is refused" sh -c "! git -C '$HOME/src/app' push origin HEAD 2>/dev/null"

    # --- the credential helper serves the token; it is never written to a repository
    check "the token is in no repository config" sh -c "! grep -rq '$TOKEN' '$HOME/src'"
    eq "the read-only URL gets a reset and the git-watchdog helper" "||$SCRIPT credential|" "$(helpers "$HOME/src/app" "$app_url")"
    eq "the helper answers with the host's token" "$TOKEN" "$(fill "$HOME/src/app" "$app_url")"
    eq "the helper sends the configured user name" "username=oauth2" "$(printf 'url=%s\n\n' "$app_url" | git -C "$HOME/src/app" credential fill | grep '^username=')"
    eq "the helper answers for host:port with that host's token" "new-token" "$(fill "$HOME/src/other" https://git.example.com:8443/team/tool.git)"
    eq "a host-level helper of the user's is reset for the read-only URL" "$TOKEN" "$(fill "$HOME/src/nested/deeper/lib" https://gitlab.com/group/sub/lib.git)"
    printf 'url=%s\nusername=oauth2\npassword=%s\n\n' "$app_url" "$TOKEN" | git -C "$HOME/src/app" credential approve
    printf 'url=%s\nusername=oauth2\npassword=%s\n\n' "$app_url" "$TOKEN" | git -C "$HOME/src/app" credential reject
    eq "the global helper is never asked, told to store or to erase" "" "$(global_calls)"
    eq "a remote on another host keeps the global helper" "global" "$(fill "$HOME/src/app" https://github.com/someone/app.git)"
    : >"$T/global-helper.log"
    check "the user's own section is saved masked" sh -c "! grep -q 'the-username' '$HOME/src/app/.git/config'"
    eq "the user's own section is recorded as present" "present" "$(git -C "$HOME/src/app" config "git-watchdog-credential.$app_url.saved")"
    eq "no own section is recorded as absent" "absent" "$(git -C "$HOME/src/nested/deeper/lib" config "git-watchdog-credential.https://gitlab.com/group/sub/lib.git.saved")"
    eq "a host-level section of the user's is untouched" "cache" "$(git -C "$HOME/src/nested/deeper/lib" config --get-all credential.https://gitlab.com.helper)"
    eq "a section with a similar name is untouched" "similar" "$(git -C "$HOME/src/app" config "credential.$app_url.bak.username")"
    # Exclusions keep working: the section is per URL, not per host.
    eq "excluded HTTPS remote on the same host keeps its URL" "https://gitlab.com/group/project.git" "$(url "$HOME/src/app" mirror)"
    eq "excluded HTTPS remote keeps pushing" "" "$(pushurl "$HOME/src/app" mirror)"
    eq "excluded HTTPS remote gets no credential section" "|" "$(helpers "$HOME/src/app" https://gitlab.com/group/project.git)"
    eq "excluded HTTPS remote keeps the user's own credentials" "global" "$(fill "$HOME/src/app" https://gitlab.com/group/project.git)"
    : >"$T/global-helper.log"
    check "the credential command is not in the help" eval "! grep -q 'credential' <<<\"\$(gwd help)\""
    eq "credential store is ignored" "" "$(printf 'protocol=https\nhost=gitlab.com\npassword=x\n\n' | gwd credential store; echo "rc=$?" | grep -v 'rc=0')"
    eq "credential erase is ignored" "" "$(printf 'protocol=https\nhost=gitlab.com\n\n' | gwd credential erase; echo "rc=$?" | grep -v 'rc=0')"
    eq "credential get for an unknown host answers nothing" "" "$(printf 'protocol=https\nhost=github.com\n\n' | gwd credential get)"
    eq "credential get for a non-HTTP protocol answers nothing" "" "$(printf 'protocol=ssh\nhost=gitlab.com\n\n' | gwd credential get)"

    # --- git watchdog snooze: confirmed in a (fake) desktop dialog
    local pr="$HOME/src/pushme" bare="$T/bare.git" zargs="$T/zenity.args" sout="$T/snooze.out"
    git init -q --bare "$bare"
    mkrepo "$pr" origin git@gitlab.com:group/push.git
    git -C "$pr" config "credential.https://gitlab.com/group/push.git.username" snoozer
    # The restored SSH URL reaches the local bare repository instead of gitlab.com.
    git -C "$pr" config "url.$bare.insteadOf" git@gitlab.com:group/push.git
    git -C "$pr" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one
    gwd sync >/dev/null
    check "snooze test repository is read-only" grep -q '^git-watchdog-read-only://' <<<"$(pushurl "$pr" origin)"
    cat >"$T/bin/zenity" <<EOF
#!/bin/sh
printf '%s\\n' "\$@" >"$zargs"
exit "\${FAKE_ZENITY_RC:-1}"
EOF
    chmod +x "$T/bin/zenity"
    snooze() { (cd "$pr" && DISPLAY=:0 "$SCRIPT" "$@" >"$sout" 2>&1); }
    readonly_pr() { grep -q '^git-watchdog-read-only://' <<<"$(pushurl "$pr" origin)"; }
    wait_readonly() { for _ in 1 2 3 4 5 6 7 8; do readonly_pr && return 0; sleep 0.5; done; return 1; }
    if [ "$(uname -s)" != Darwin ]; then # macOS would fall back to osascript
        check "snooze without a display is refused" eval "! (cd '$pr' && env -u DISPLAY -u WAYLAND_DISPLAY '$SCRIPT' snooze >/dev/null 2>&1)"
        check "refused snooze keeps read-only mode" readonly_pr
    fi
    check "snooze rejects a bad duration" eval "! FAKE_ZENITY_RC=0 snooze snooze 5x"
    check "snooze rejects a too long duration" eval "! FAKE_ZENITY_RC=0 snooze snooze 99999"
    check "cancelled snooze fails" eval "! FAKE_ZENITY_RC=1 snooze snooze"
    check "cancelled snooze reports it" grep -q 'Snooze .*cancelled' "$sout"
    check "cancelled snooze keeps read-only mode" readonly_pr
    check "a timed-out zenity dialog cancels" eval "! FAKE_ZENITY_RC=5 snooze snooze && grep -q 'Snooze .*cancelled' '$sout'"
    printf '#!/bin/sh\necho "cannot open display: :0" >&2\nexit 255\n' >"$T/bin/zenity.broken"
    chmod +x "$T/bin/zenity.broken"
    mv "$T/bin/zenity" "$T/bin/zenity.ok" && mv "$T/bin/zenity.broken" "$T/bin/zenity"
    check "a dialog that cannot be shown fails the snooze" eval "! snooze snooze"
    check "a dialog that cannot be shown is reported as such" grep -q 'Snooze .*dialog could not be shown' "$sout"
    check "the dialog error is shown" grep -q 'cannot open display: :0' "$sout"
    check "the dialog error is logged" grep -q 'snooze dialog could not be shown: zenity exited with status 255' "$LOG"
    mv "$T/bin/zenity.ok" "$T/bin/zenity"
    FAKE_ZENITY_RC=1 snooze snooze # for the argument checks below
    check "snooze asks with Cancel as the default" grep -qx -- '--default-cancel' "$zargs"
    check "snooze dialog times out" grep -qx -- '--timeout=30' "$zargs"
    check "snooze dialog names the duration" grep -q 'for 60 seconds' "$zargs"
    # In the snap, zenity runs through the gnome extension's command chain.
    mkdir -p "$T/fakesnap/snap/command-chain"
    cat >"$T/fakesnap/snap/command-chain/gpu-2604-wrapper" <<EOF
#!/bin/sh
echo gpu-wrapper >>"$T/chain.used"
exec "\$@"
EOF
    cat >"$T/fakesnap/snap/command-chain/desktop-launch" <<EOF
#!/bin/sh
echo "desktop-launch \$GDK_PIXBUF_MODULE_FILE" >>"$T/chain.used"
exec "\$@"
EOF
    chmod +x "$T/fakesnap/snap/command-chain/"*
    (cd "$pr" && SNAP="$T/fakesnap" GIT_WATCHDOG_CONFIG="$CFG" DISPLAY=:0 FAKE_ZENITY_RC=1 "$SCRIPT" snooze >/dev/null 2>&1)
    eq "the snap runs zenity through the GPU wrapper, then the desktop launcher" "gpu-wrapper desktop-launch" "$(awk '{print $1}' "$T/chain.used" | tr '\n' ' ' | sed 's/ $//')"
    check "the dialog still ran through the chain" grep -qx -- '--default-cancel' "$zargs"
    check "the launcher gets the snap's own pixbuf loader cache" grep -q "/snap/git-watchdog/common/.cache/gdk-pixbuf-loaders.cache" "$T/chain.used"
    rm -f "$zargs"
    check "dry-run snooze does not ask" eval "FAKE_ZENITY_RC=0 snooze --dry-run snooze && grep -q 'would ask' '$sout' && ! test -e '$zargs'"
    check "dry-run snooze keeps read-only mode" readonly_pr

    check "confirmed snooze succeeds" eval "FAKE_ZENITY_RC=0 snooze snooze 30"
    check "snooze restores the original remote" eval "! readonly_pr && test \"\$(url '$pr' origin)\" = git@gitlab.com:group/push.git"
    eq "snooze restores the user's own credential settings" "snoozer|" "$(git -C "$pr" config --local --get-regexp '^credential\.' | sed 's/^[^ ]* //' | tr '\n' '|')"
    gwd sync >/dev/null
    check "sync leaves a snoozed repository alone" eval "! readonly_pr"
    check "plain git push works while snoozed" git -C "$pr" push -q origin HEAD:refs/heads/main
    check "the push re-applies read-only mode" wait_readonly
    sleep 0.5
    check "the push is reported in the terminal" grep -q 'push to origin/main detected, read-only mode re-applied' "$sout"
    check "the snooze is dropped after the push" eval "! git -C '$pr' config git-watchdog.snooze-until >/dev/null"
    eq "the read-only URL is back after the push" "https://gitlab.com/group/push.git" "$(url "$pr" origin)"
    eq "the credential helper is back after the push" "||$SCRIPT credential|" "$(helpers "$pr" https://gitlab.com/group/push.git)"

    check "short snooze succeeds" eval "FAKE_ZENITY_RC=0 snooze snooze 1"
    git -C "$pr" fetch -q origin # a fetch does not end the snooze early
    check "the snooze ends on its own" wait_readonly
    sleep 0.5
    check "the end of the snooze is reported" grep -q 'snooze of 1s ended without a push' "$sout"
    check "only the snoozed repository was restored" eval "! grep 'restore remote' '$LOG' | grep -qv pushme"
    rm -f "$T/bin/zenity"
    # xmessage is the fallback (and the only dialog in the snap); a timeout exits with 0.
    if ! command -v zenity >/dev/null && ! command -v kdialog >/dev/null; then
        cat >"$T/bin/xmessage" <<EOF
#!/bin/sh
printf '%s\\n' "\$@" >"$zargs"
exit "\${FAKE_XMESSAGE_RC:-0}"
EOF
        chmod +x "$T/bin/xmessage"
        check "xmessage timeout cancels the snooze" eval "! FAKE_XMESSAGE_RC=0 snooze snooze"
        check "xmessage has Cancel as the default" grep -qx -- 'Cancel' "$zargs"
        check "xmessage Allow button snoozes" eval "FAKE_XMESSAGE_RC=101 snooze snooze 1 && ! readonly_pr"
        check "the xmessage snooze ends on its own" wait_readonly
        rm -f "$T/bin/xmessage"
    fi

    # --- a host without a token keeps the original fetch URL, push stays blocked
    GIT_WATCHDOG_TOKEN="" gwd init gitlab.com >/dev/null
    gwd sync >/dev/null
    eq "removing the token restores the fetch URL" "git@gitlab.com:group/app.git" "$(url "$HOME/src/app" origin)"
    check "removing the token keeps push disabled" grep -q '^git-watchdog-read-only://' <<<"$(pushurl "$HOME/src/app" origin)"
    eq "removing the token restores the user's own credential settings" "the-username" "$(git -C "$HOME/src/app" config "credential.$app_url.username")"
    check "removing the token drops the saved credential state" eval "! git -C '$HOME/src/app' config --get-regexp '^git-watchdog-credential\.' >/dev/null"

    # --- token rotation refreshes URLs
    GIT_WATCHDOG_TOKEN="rotated" gwd init gitlab.com >/dev/null
    gwd sync >/dev/null
    eq "a token brings the read-only URL back" "$app_url" "$(url "$HOME/src/app" origin)"
    local rotated_snapshot
    rotated_snapshot="$(snapshot)"
    GIT_WATCHDOG_TOKEN="rotated-again" gwd init gitlab.com >/dev/null
    eq "token rotation needs no repository change" "nothing to change" "$(gwd sync | sed -n 's/.*Remotes *\([a-z ]*\) (.*/\1/p')"
    eq "token rotation keeps the repository config" "$rotated_snapshot" "$(snapshot)"
    eq "the helper answers with the rotated token" "rotated-again" "$(fill "$HOME/src/app" "$app_url")"

    # --- rename while masked is adopted
    git -C "$HOME/src/app" remote rename origin upstream
    gwd sync >/dev/null
    check "renamed remote keeps its saved state" grep -q '^gwd1:' <<<"$(git -C "$HOME/src/app" config git-watchdog.upstream.url)"
    git -C "$HOME/src/app" remote rename upstream origin
    gwd sync >/dev/null

    # --- inactive: exact revert
    stop_fake
    gwd sync >/dev/null
    eq "revert restores exact original config" "$before" "$(snapshot)"
    eq "revert restores the user's credential section in order" "$app_before" "$(own_section "$HOME/src/app")"

    # --- per-URL sections: several remotes on one host
    local mr="$HOME/src/multi"
    mkrepo "$mr" origin git@gitlab.com:group/one.git
    git -C "$mr" remote add second git@gitlab.com:group/two.git
    git -C "$mr" remote add again git@gitlab.com:group/one.git
    start_fake
    gwd sync >/dev/null
    eq "each remote URL gets a section of its own" "2" "$(git -C "$mr" config --local --get-regexp '^credential\..*\.helper$' | grep -c ' .*credential$')"
    git -C "$mr" remote remove second
    gwd sync >/dev/null
    eq "the section of a removed remote is removed" "|" "$(helpers "$mr" https://gitlab.com/group/two.git)"
    eq "the other remote keeps its section" "||$SCRIPT credential|" "$(helpers "$mr" https://gitlab.com/group/one.git)"
    stop_fake
    gwd sync >/dev/null
    check "no credential settings are left behind" eval "! git -C '$mr' config --local --get-regexp '^(credential|git-watchdog-credential)\.' >/dev/null"
    rm -rf "$mr"

    # --- repositories left in read-only mode by git-watchdog 0.4 (token in the URL)
    local old="$HOME/src/old" old_url="https://gitlab.com/group/old.git"
    mkrepo "$old" origin git@gitlab.com:group/old.git
    old_layout() { # what 0.4 left behind: token URL, no credential section of ours, a section of the user's
        git -C "$old" config remote.origin.url "https://oauth2:$TOKEN@gitlab.com/group/old.git"
        git -C "$old" config --remove-section "credential.$old_url" 2>/dev/null
        git -C "$old" config --remove-section "git-watchdog-credential.$old_url" 2>/dev/null
        git -C "$old" config "credential.$old_url.username" keep
    }
    start_fake
    gwd sync >/dev/null
    old_layout
    gwd sync >/dev/null
    eq "old layout: the token URL is replaced while active" "$old_url" "$(url "$old" origin)"
    eq "old layout: the credential helper is installed" "||$SCRIPT credential|" "$(helpers "$old" "$old_url")"
    old_layout
    stop_fake
    gwd sync >/dev/null
    eq "old layout: the original remote is restored" "git@gitlab.com:group/old.git" "$(url "$old" origin)"
    eq "old layout: the user's section is left alone" "keep" "$(git -C "$old" config --local --get-regexp '^credential\.' | sed 's/^[^ ]* //')"
    check "old layout: no state is left behind" eval "! git -C '$old' config --local --get-regexp '^git-watchdog' >/dev/null"
    rm -rf "$old"

    # --- no hosts configured: all remotes get pushing disabled, URLs unchanged
    awk '/^remote:/ {exit} {print}' "$CFG" >"$tmp" && printf 'remote:\n' >>"$tmp" && cp "$tmp" "$CFG"
    start_fake
    gwd sync >/dev/null
    eq "all-remotes mode keeps fetch URL" "https://github.com/someone/app.git" "$(url "$HOME/src/app" github)"
    check "all-remotes mode disables push" grep -q '^git-watchdog-read-only://' <<<"$(pushurl "$HOME/src/app" github)"
    stop_fake
    gwd sync >/dev/null
    eq "all-remotes mode reverts exactly" "$before" "$(snapshot)"

    # --- daemon
    cp "$T/cfg.full" "$CFG" # config with hosts again
    GIT_WATCHDOG_TOKEN="$TOKEN" gwd init gitlab.com >/dev/null
    out="$(gwd status)"
    check "status starts the daemon" grep -q 'Daemon .*running' <<<"$out"
    check "status shows inactive" grep -q 'Read-only .*inactive' <<<"$out"
    start_fake
    sleep 3
    eq "daemon masks when process starts" "$app_url" "$(url "$HOME/src/app" origin)"
    stop_fake
    sleep 3
    eq "daemon reverts when process exits" "$before" "$(snapshot)"
    out="$(gwd status)"
    local pid1 pid2
    pid1="$(sed -n 's/.*running (pid \([0-9]*\)).*/\1/p' <<<"$out")"
    pid2="$(sed -n 's/.*running (pid \([0-9]*\)).*/\1/p' <<<"$(gwd status)")"
    eq "status reuses the running daemon" "$pid1" "$pid2"
    gwd stop >/dev/null
    check "stop terminates the daemon" sh -c "! kill -0 $pid1 2>/dev/null"

    # --- an outdated daemon is replaced (git pull, snap refresh or reinstall)
    local copy="$T/bin/git-watchdog-copy.sh" pid_b pidfile
    cp "$SCRIPT" "$copy"
    "$copy" start >/dev/null
    sleep 1.1
    touch "$copy" # "update" the program
    sleep 3
    check "daemon restarts itself after the program changed" grep -q 'was updated; restarting the daemon' "$LOG"
    check "restarted daemon is running" sh -c "kill -0 \$(cat '$GIT_WATCHDOG_RUN_DIR/git-watchdog-$(id -u).lock/pid')"
    "$copy" stop >/dev/null
    # A daemon that is older than the program (e.g. left over from a removed
    # snap) is replaced by "status" (or by the daemon itself, whichever is first).
    "$copy" start >/dev/null
    pidfile="$GIT_WATCHDOG_RUN_DIR/git-watchdog-$(id -u).lock/pid"
    touch -t 200001010000 "$pidfile"
    pid_b="$("$copy" status | sed -n 's/.*running (pid \([0-9]*\)).*/\1/p')"
    check "status reports a running daemon after replacing an outdated one" test -n "$pid_b"
    check "the running daemon is not older than the program" sh -c "! test '$copy' -nt '$pidfile'"
    "$copy" stop >/dev/null

    # --- a snap refresh moves the running daemon to the new revision
    local snaproot="$T/snaproot" daemon_cmd
    mkdir -p "$snaproot/gwd/r1/bin" "$snaproot/gwd/r2/bin" "$T/snapcommon"
    cp "$SCRIPT" "$snaproot/gwd/r1/bin/git-watchdog"
    cp "$SCRIPT" "$snaproot/gwd/r2/bin/git-watchdog"
    touch -t 200001010000 "$snaproot/gwd/r1/bin/git-watchdog" "$snaproot/gwd/r2/bin/git-watchdog"
    ln -s r1 "$snaproot/gwd/current"
    cp "$CFG" "$T/snapcommon/config.yaml"
    GIT_WATCHDOG_SNAP_ROOT="$snaproot" SNAP="$snaproot/gwd/r1" SNAP_REVISION=r1 SNAP_INSTANCE_NAME=gwd \
        SNAP_USER_COMMON="$T/snapcommon" SNAP_USER_DATA="$T/snapdata/r1" \
        "$snaproot/gwd/r1/bin/git-watchdog" start >/dev/null
    ln -sfn r2 "$snaproot/gwd/current"
    sleep 3
    check "daemon notices the snap refresh" grep -q 'snap refreshed from revision r1 to r2' "$LOG"
    daemon_cmd="$(ps -p "$(cat "$GIT_WATCHDOG_RUN_DIR/git-watchdog-$(id -u).lock/pid")" -o command= 2>/dev/null)"
    check "daemon runs the new revision" grep -q "/gwd/r2/bin/git-watchdog daemon" <<<"$daemon_cmd"
    GIT_WATCHDOG_SNAP_ROOT="$snaproot" SNAP="$snaproot/gwd/r2" SNAP_REVISION=r2 SNAP_INSTANCE_NAME=gwd \
        SNAP_USER_COMMON="$T/snapcommon" "$snaproot/gwd/r2/bin/git-watchdog" stop >/dev/null

    # --- the helper path: the snap's command, never a revision directory
    # $snaproot/bin/gwd stands in for /snap/bin/git-watchdog: like snapd, it sets the snap environment.
    mkdir -p "$snaproot/bin"
    cat >"$snaproot/bin/gwd" <<EOF
#!/bin/sh
SNAP="$snaproot/gwd/r2" SNAP_REVISION=r2 SNAP_INSTANCE_NAME=gwd SNAP_USER_COMMON="$T/snapcommon" GIT_WATCHDOG_SNAP_ROOT="$snaproot" exec "$snaproot/gwd/r2/bin/git-watchdog" "\$@"
EOF
    chmod +x "$snaproot/bin/gwd"
    start_fake
    "$snaproot/bin/gwd" sync >/dev/null
    eq "the snap writes its command as the helper" "||$snaproot/bin/gwd credential|" "$(helpers "$HOME/src/app" "$app_url")"
    eq "the helper works through the snap's command" "$TOKEN" "$(fill "$HOME/src/app" "$app_url")"

    # Moving between the snap and the script (or moving the script) refreshes the path.
    gwd sync >/dev/null
    eq "the script writes its own path as the helper" "||$SCRIPT credential|" "$(helpers "$HOME/src/app" "$app_url")"
    check "a refresh is reported" grep -q "refresh credential helper for $app_url" "$LOG"
    check "an unchanged helper needs no change" eval "grep -q 'Remotes .*nothing to change' <<<\"\$(gwd sync)\""

    # A config file that is not the default one is passed to the helper.
    mkdir -p "$T/alt"
    cp "$CFG" "$T/alt/config.yaml"
    GIT_WATCHDOG_CONFIG="$T/alt/config.yaml" gwd sync >/dev/null
    eq "a non-default config is passed to the helper" "||$SCRIPT credential --config $T/alt/config.yaml|" "$(helpers "$HOME/src/app" "$app_url")"
    sed -i.bak "s/read-only-token: .*$TOKEN.*/read-only-token: alt-token/" "$T/alt/config.yaml"
    eq "the helper reads the config it was given" "alt-token" "$(fill "$HOME/src/app" "$app_url")"

    # A path with a space is quoted.
    mkdir -p "$T/with space"
    cp "$SCRIPT" "$T/with space/git-watchdog.sh"
    "$T/with space/git-watchdog.sh" sync >/dev/null
    # The helper path is the physical one (on macOS, $TMPDIR under /var is /private/var).
    local space_dir
    space_dir="$(cd -P "$T/with space" && pwd)"
    eq "a path with a space is quoted" "||!'$space_dir/git-watchdog.sh' credential|" "$(helpers "$HOME/src/app" "$app_url")"
    eq "the helper works from a path with a space" "$TOKEN" "$(fill "$HOME/src/app" "$app_url")"
    stop_fake
    gwd sync >/dev/null
    eq "the helper tests leave the original config" "$before" "$(snapshot)"

    # --- log hygiene
    eq "log is owner-only" "600" "$(stat -c %a "$LOG" 2>/dev/null || stat -f %Lp "$LOG")"
    check "log never contains the token" sh -c "! grep -q '$TOKEN' '$LOG'"
    check "log contains activity" grep -q 'read-only mode ACTIVE' "$LOG"

    # --- create-test-environment (hidden developer command)
    local te="$HOME/git-watchdog-test-environment" te_pid
    check "create-test-environment is not in the help" eval "! grep -q create-test-environment <<<\"\$(gwd help)\""
    check "create-test-environment is completed" eval "grep -q create-test-environment <<<\"\$(gwd completion)\""
    out="$(gwd create-test-environment)"
    check "create-test-environment prints how to use it" grep -q '\. ~/git-watchdog-test-environment/env.sh' <<<"$out"
    check "create-test-environment refuses to overwrite" eval "! gwd create-test-environment >/dev/null 2>&1"
    eq "test environment config is owner-only" "600" "$(stat -c %a "$te/config.yaml" 2>/dev/null || stat -f %Lp "$te/config.yaml")"
    (
        # shellcheck disable=SC1091
        . "$te/env.sh"
        "$TEST_ENV/fake-monitored-process" &
        te_pid=$!
        sleep 0.5
        git-watchdog-test sync >/dev/null
        check "test environment: app gets the token-free URL" test "$(url "$te/test-repos/app" origin)" = "https://gitlab.com/demo/app.git"
        check "test environment: app gets the credential helper" grep -q "credential --config $te/config.yaml|\$" <<<"$(helpers "$te/test-repos/app" https://gitlab.com/demo/app.git)"
        check "test environment: app cannot push" eval "! git -C '$te/test-repos/app' push -q origin HEAD:refs/heads/main 2>/dev/null"
        check "test environment: app can fetch from its local remote" git -C "$te/test-repos/app" fetch -q origin
        check "test environment: tool keeps its fetch URL" test "$(url "$te/test-repos/tool" origin)" = "https://git.example.com/demo/tool.git"
        check "test environment: excluded is left alone" eval "! git -C '$te/test-repos/excluded' config remote.origin.pushurl >/dev/null"
        kill "$te_pid"
        wait "$te_pid" 2>/dev/null
        git-watchdog-test sync >/dev/null
        check "test environment: app is restored" test "$(url "$te/test-repos/app" origin)" = "git@gitlab.com:demo/app.git"
        check "test environment: app can push again" git -C "$te/test-repos/app" push -q origin HEAD:refs/heads/main
        printf '%s %s\n' "$PASS" "$FAIL" >"$T/te.counts"
    )
    read -r PASS FAIL <"$T/te.counts"
    check "test environment does not touch the other repositories" test -z "$(git -C "$HOME/src/app" config --get-regexp '^git-watchdog\.')"
    rm -rf "$te"

    # --- the daemon refreshes an outdated completion file (e.g. after a snap refresh)
    gwd stop >/dev/null
    rm -f "$completion"
    printf '# Installed by "git watchdog init".\ncomplete -W "status" git-watchdog\n' >"$completion"
    gwd start >/dev/null
    sleep 1
    check "the daemon refreshes an outdated completion" grep -q snooze "$completion"
    check "the daemon logs the completion refresh" grep -q 'updated the bash completion' "$LOG"

    # --- uninstall (keeps the config by default)
    start_fake
    sleep 3
    out="$(gwd --dry-run uninstall)"
    check "uninstall --dry-run reports what it would remove" grep -q 'Completion .*would remove ~/.local/share/bash-completion' <<<"$out"
    check "uninstall --dry-run reports the remotes" grep -q 'Remotes .*would apply' <<<"$out"
    check "uninstall --dry-run keeps the daemon" eval "grep -q 'Daemon .*running' <<<\"\$(gwd status --dry-run)\""
    check "uninstall --dry-run keeps read-only mode" grep -q '^git-watchdog-read-only://' <<<"$(pushurl "$HOME/src/app" origin)"
    gwd uninstall >/dev/null
    stop_fake
    check "uninstall stops the daemon" sh -c "! test -d '$GIT_WATCHDOG_RUN_DIR/git-watchdog-$(id -u).lock'"
    eq "uninstall restores the remotes" "$before" "$(snapshot)"
    check "uninstall removes the git command link" sh -c "! test -e '$HOME/.local/bin/git-watchdog'"
    check "uninstall removes the completion" sh -c "! test -e '$completion'"
    check "uninstall removes the log" sh -c "! test -e '$LOG'"
    check "uninstall keeps the config" test -f "$CFG"
    gwd uninstall --remove-config >/dev/null
    check "uninstall --remove-config removes the config" sh -c "! test -e '$CFG'"

    rm -rf "$T"
}

run_suite

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
