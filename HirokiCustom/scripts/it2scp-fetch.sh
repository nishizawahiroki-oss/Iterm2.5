#!/bin/bash
#
# it2scp-fetch.sh — download a remote path over ssh into a local directory,
# running detached inside a local tmux session, while streaming machine
# readable progress into a file that iTerm2 tails to draw its HUD.
#
# Invoked by iTerm2 when the user cmd-clicks a path in an ssh session, and
# usable by hand.
#
# Usage:
#   it2scp-fetch.sh --host HOST --remote PATH [options]
#
#   --host HOST        ssh destination as reported by shell integration, either
#                      "user@hostname" or a bare hostname. It is resolved
#                      against ~/.ssh/config so the hostname the remote box
#                      calls itself (e.g. "login-node-01") maps back to the
#                      alias you actually use ("cluster1") and therefore
#                      picks up its ProxyJump / IdentityFile / Port.
#   --remote PATH      absolute path on the remote host.
#   --dest-root DIR    local root to download into. Default ~/Downloads/iterm-scp
#   --id ID            transfer id. Default derived from host, name and pid.
#   --progress-dir DIR where to write ID.json. Default ~/.cache/iterm2-scp
#   --session NAME     tmux session to run in. Default it2scp
#   --no-tmux          run in the foreground instead of detaching into tmux.
#   --no-search        fail instead of searching when the path does not exist.
#   --search-depth N   how deep to search. Default 4.
#   --resolve-only     print the resolved ssh target and exit.
#   --from-env         take every option from IT2SCP_* environment variables
#                      instead of argv. Used internally when re-entering under
#                      tmux, so that paths containing quotes cannot break the
#                      command line.
#
# The progress file is one line of JSON, rewritten atomically on each update:
#   {"id":..,"state":"running","percent":42,"speed":"10.2MB/s","eta":"00:12",
#    "name":"foo.bin","host":..,"remote":..,"dest":..,"error":null,"updated":..}
# state is one of: starting | running | done | error

set -uo pipefail

PROG=${0##*/}

die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 2; }

usage() { sed -n '2,42p' "$0" | sed 's/^#\{1,\} \{0,1\}//'; }

# ---------------------------------------------------------------- arguments

HOST=""
REMOTE=""
DEST_ROOT="$HOME/Downloads/iterm-scp"
ID=""
PROGRESS_DIR="$HOME/.cache/iterm2-scp"
TMUX_SESSION="it2scp"
USE_TMUX=1
RESOLVE_ONLY=0
SEARCH=1
SEARCH_DEPTH=4
SEARCH_LIMIT=20

if [ "${1-}" = "--from-env" ]; then
    HOST=${IT2SCP_HOST-}
    REMOTE=${IT2SCP_REMOTE-}
    DEST_ROOT=${IT2SCP_DEST_ROOT:-$DEST_ROOT}
    ID=${IT2SCP_ID-}
    PROGRESS_DIR=${IT2SCP_PROGRESS_DIR:-$PROGRESS_DIR}
    SEARCH=${IT2SCP_SEARCH:-1}
    SEARCH_DEPTH=${IT2SCP_SEARCH_DEPTH:-$SEARCH_DEPTH}
    USE_TMUX=0
else
    while [ $# -gt 0 ]; do
        case "$1" in
            --host)         HOST=${2-}; shift 2 ;;
            --remote)       REMOTE=${2-}; shift 2 ;;
            --dest-root)    DEST_ROOT=${2-}; shift 2 ;;
            --id)           ID=${2-}; shift 2 ;;
            --progress-dir) PROGRESS_DIR=${2-}; shift 2 ;;
            --session)      TMUX_SESSION=${2-}; shift 2 ;;
            --no-tmux)      USE_TMUX=0; shift ;;
            --no-search)    SEARCH=0; shift ;;
            --search-depth) SEARCH_DEPTH=${2-}; shift 2 ;;
            --resolve-only) RESOLVE_ONLY=1; shift ;;
            -h|--help)      usage; exit 0 ;;
            *)              die "unknown argument: $1" ;;
        esac
    done
fi

[ -n "$HOST" ] || die "--host is required"

# ------------------------------------------------------- ssh host resolution
#
# Shell integration reports the hostname the remote box calls itself, which is
# frequently not the alias in ~/.ssh/config that carries the ProxyJump, Port
# and IdentityFile needed to reach it. Prefer an alias that resolves to the
# same hostname; fall back to the input unchanged.

ssh_aliases() {
    [ -r "$HOME/.ssh/config" ] || return 0
    awk '
        tolower($1) == "host" {
            for (i = 2; i <= NF; i++)
                if ($i !~ /[*?!]/) print $i
        }
    ' "$HOME/.ssh/config"
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

resolve_ssh_target() {
    local input=$1 host=$1 alias resolved want want_short got

    case "$input" in
        *@*) host=${input#*@} ;;
    esac

    # An exact alias match wins outright.
    while IFS= read -r alias; do
        [ "$alias" = "$host" ] && { printf '%s\n' "$host"; return 0; }
    done < <(ssh_aliases)

    # Otherwise find an alias whose resolved hostname matches. Compare case
    # insensitively and also on the short name so "foo" matches "foo.corp.com".
    want=$(lower "$host")
    want_short=${want%%.*}
    while IFS= read -r alias; do
        resolved=$(ssh -G "$alias" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')
        [ -n "$resolved" ] || continue
        got=$(lower "$resolved")
        if [ "$got" = "$want" ] || [ "${got%%.*}" = "$want_short" ]; then
            printf '%s\n' "$alias"
            return 0
        fi
    done < <(ssh_aliases)

    printf '%s\n' "$input"
}

SSH_TARGET=$(resolve_ssh_target "$HOST")

if [ "$RESOLVE_ONLY" = 1 ]; then
    printf '%s\n' "$SSH_TARGET"
    exit 0
fi

[ -n "$REMOTE" ] || die "--remote is required"

# ------------------------------------------------------------- derived paths

sanitize() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

HOST_DIR=$(sanitize "${SSH_TARGET#*@}")

BASENAME=${REMOTE%/}
BASENAME=${BASENAME##*/}
[ -n "$BASENAME" ] || BASENAME="download"

[ -n "$ID" ] || ID=$(sanitize "$HOST_DIR-$BASENAME-$$")

DEST_DIR="$DEST_ROOT/$HOST_DIR"
PROGRESS_FILE="$PROGRESS_DIR/$ID.json"

mkdir -p "$DEST_DIR" "$PROGRESS_DIR" || die "cannot create $DEST_DIR"

# ------------------------------------------------------------ progress output

json_escape() {
    printf '%s' "$1" | LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\n\r\t'
}

emit() {
    # emit STATE PERCENT SPEED ETA [ERROR]
    local state=$1 percent=$2 speed=$3 eta=$4 err=${5-}
    local errfield="null"
    [ -n "$err" ] && errfield="\"$(json_escape "$err")\""
    local tmp="$PROGRESS_FILE.tmp.$$"
    printf '{"id":"%s","state":"%s","percent":%s,"speed":"%s","eta":"%s","name":"%s","host":"%s","remote":"%s","dest":"%s","error":%s,"updated":%s}\n' \
        "$(json_escape "$ID")" "$state" "${percent:-0}" \
        "$(json_escape "$speed")" "$(json_escape "$eta")" \
        "$(json_escape "$BASENAME")" "$(json_escape "$SSH_TARGET")" \
        "$(json_escape "$REMOTE")" "$(json_escape "$DEST_DIR/$BASENAME")" \
        "$errfield" "$(date +%s)" > "$tmp" && mv -f "$tmp" "$PROGRESS_FILE"
}

finish_error() {
    emit error 0 "" "" "$1"
}

# --------------------------------------------------------------- the transfer

# Single-quote a string for the remote shell: scp splits its argument at the
# first colon and hands the remainder to the remote shell, so the path has to
# survive spaces, globs and quotes.
shell_quote_remote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Size in KiB of a local path, 0 if it does not exist yet.
local_kib() {
    [ -e "$1" ] || { printf '0\n'; return; }
    du -sk -- "$1" 2>/dev/null | awk '{ print $1; exit }'
}

# Size in KiB of the remote path, empty if it cannot be determined. Asking the
# remote costs one extra ssh round trip but buys a real percentage, which
# parsing scp's tty progress meter cannot give us without a pty.
remote_kib() {
    ssh -o BatchMode=yes -o ConnectTimeout=20 "$SSH_TARGET" \
        "du -sk -- $(shell_quote_remote "$REMOTE") 2>/dev/null | head -1" 2>/dev/null \
        | awk '{ print $1 + 0; exit }'
}

human_rate() {
    # KiB/s -> human string
    awk -v k="$1" 'BEGIN {
        if (k >= 1048576) printf "%.1fGB/s", k / 1048576;
        else if (k >= 1024) printf "%.1fMB/s", k / 1024;
        else printf "%.0fKB/s", k;
    }'
}

human_eta() {
    awk -v s="$1" 'BEGIN {
        if (s < 0 || s > 359999) { print "--:--"; exit }
        h = int(s / 3600); m = int((s % 3600) / 60); sec = int(s % 60);
        if (h > 0) printf "%d:%02d:%02d", h, m, sec; else printf "%02d:%02d", m, sec;
    }'
}

# Resolve a remote path that may not exist where we guessed.
#
# iTerm2 turns the clicked text into an absolute path by joining it with the
# session's remote working directory, which is right only when the file sits
# directly under that directory. A build log printed as "out.log" but living in
# "logs/out.log" would not be found. So when the joined path does not exist,
# walk up to the nearest ancestor that does — that is the working directory the
# join started from — and search under it for the basename.
#
# Everything happens in one ssh round trip, and the search is bounded by depth
# and by the number of results so that clicking a common name like "log" in a
# home directory cannot turn into a filesystem-wide crawl.
resolve_remote_path() {
    [ "$SEARCH" = 1 ] || { printf '%s\n' "$REMOTE"; return 0; }

    local remote_script
    remote_script=$(cat <<REMOTE_EOF
p=$(shell_quote_remote "$REMOTE")
if [ -e "\$p" ]; then printf '%s\n' "\$p"; exit 0; fi
b=\$(basename -- "\$p")
d=\$(dirname -- "\$p")
while [ "\$d" != "/" ] && [ ! -d "\$d" ]; do d=\$(dirname -- "\$d"); done
[ -d "\$d" ] || exit 1
find "\$d" -maxdepth $SEARCH_DEPTH -name "\$b" -print 2>/dev/null | head -$SEARCH_LIMIT
REMOTE_EOF
)
    ssh -o BatchMode=yes -o ConnectTimeout=20 "$SSH_TARGET" "$remote_script" 2>/dev/null
}

run_transfer() {
    emit starting 0 "" ""

    local errlog rc total target matches count
    errlog=$(mktemp "${TMPDIR:-/tmp}/it2scp.err.XXXXXX")

    matches=$(resolve_remote_path)
    count=$(printf '%s' "$matches" | grep -c . )
    if [ "$count" -eq 0 ]; then
        finish_error "Could not find “${BASENAME}” on ${SSH_TARGET}, at ${REMOTE} or anywhere within ${SEARCH_DEPTH} levels of the nearest existing parent directory."
        rm -f "$errlog"
        return 1
    fi
    if [ "$count" -gt 1 ]; then
        local list
        list=$(printf '%s' "$matches" | tr '\n' ' ')
        finish_error "“${BASENAME}” is ambiguous on ${SSH_TARGET}: ${list}. Click a longer path to disambiguate."
        rm -f "$errlog"
        return 1
    fi
    REMOTE=$matches
    BASENAME=${REMOTE##*/}

    target="$DEST_DIR/$BASENAME"

    total=$(remote_kib)
    [ -n "$total" ] && [ "$total" -gt 0 ] 2>/dev/null || total=""

    # -q silences the progress meter we are no longer parsing, which also means
    # scp needs no pty and its exit status reaches us directly.
    scp -q -r -p -o BatchMode=yes -o ConnectTimeout=20 \
        "$SSH_TARGET:$(shell_quote_remote "$REMOTE")" "$DEST_DIR/" 2>"$errlog" &
    local scp_pid=$!

    # Poll the growing local copy to derive percent, rate and ETA.
    local prev_kib=0 prev_ts cur_kib now dt dk rate pct eta
    prev_ts=$(date +%s)
    while kill -0 "$scp_pid" 2>/dev/null; do
        sleep 0.4
        cur_kib=$(local_kib "$target")
        now=$(date +%s)
        dt=$((now - prev_ts))
        if [ "$dt" -ge 1 ]; then
            dk=$((cur_kib - prev_kib))
            [ "$dk" -lt 0 ] && dk=0
            rate=$(human_rate "$((dk / dt))")
            if [ -n "$total" ]; then
                pct=$(awk -v c="$cur_kib" -v t="$total" 'BEGIN { p = c * 100 / t; if (p > 99) p = 99; printf "%d", p }')
                if [ "$dk" -gt 0 ]; then
                    eta=$(human_eta "$(( (total - cur_kib) * dt / dk ))")
                else
                    eta="--:--"
                fi
            else
                # Unknown total: report -1 so the HUD can show an indeterminate bar.
                pct=-1
                eta="--:--"
            fi
            emit running "$pct" "$rate" "$eta"
            prev_kib=$cur_kib
            prev_ts=$now
        fi
    done

    wait "$scp_pid"
    rc=$?

    if [ "$rc" -eq 0 ]; then
        emit done 100 "" ""
    else
        local msg
        msg=$(grep -viE '^[[:space:]]*$' "$errlog" | tail -3 | tr '\n' ' ')
        [ -n "$msg" ] || msg="scp exited with status $rc"
        emit error 0 "" "" "$msg"
    fi

    rm -f "$errlog"
    return "$rc"
}

# ------------------------------------------------------------------ dispatch

if [ "$USE_TMUX" = 0 ]; then
    run_transfer
    exit $?
fi

command -v tmux >/dev/null 2>&1 || die "tmux not found in PATH"

# Publish a starting record right away so the HUD appears without waiting for
# tmux to spin up.
emit starting 0 "" ""

SELF="$(cd "$(dirname "$0")" && pwd)/$PROG"

# One long lived session with one window per transfer, so the user can run
# `tmux attach -t it2scp` to watch or kill any of them. Options travel as
# environment variables (tmux -e) rather than in the command line, so paths
# containing quotes cannot break it.
tmux_env=(
    -e "IT2SCP_HOST=$SSH_TARGET"
    -e "IT2SCP_REMOTE=$REMOTE"
    -e "IT2SCP_DEST_ROOT=$DEST_ROOT"
    -e "IT2SCP_ID=$ID"
    -e "IT2SCP_PROGRESS_DIR=$PROGRESS_DIR"
)

if tmux has-session -t "=$TMUX_SESSION" 2>/dev/null; then
    tmux new-window -d -t "=$TMUX_SESSION" -n "$ID" "${tmux_env[@]}" "'$SELF' --from-env"
else
    tmux new-session -d -s "$TMUX_SESSION" -n "$ID" "${tmux_env[@]}" "'$SELF' --from-env"
fi

printf '%s\n' "$PROGRESS_FILE"
