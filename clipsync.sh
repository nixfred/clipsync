#!/usr/bin/env bash
# clipsync — bidirectional clipboard bridge: Linux (Wayland) <-> macOS, with
# iPhone photos and text riding in over Apple's Universal Clipboard.
#
# One poll loop, both directions, over a multiplexed SSH connection to the Mac
# (set ControlMaster/ControlPersist in ~/.ssh/config — see README). If the Mac
# is unreachable, backs off and retries. The only thing that runs on the Mac
# is the read-only uc-pull LaunchAgent (mac/) that keeps Universal Clipboard
# resolving in the GUI session.
#
# Loop-guard: a single last-synced content hash. Whichever side shows a hash
# we have not seen wins the tick and is copied to the other side. Content we
# just ferried matches the stored hash and is ignored, so it never ping-pongs.
#
# PHONE-FIRST ORDERING: an iPhone photo arrives on the Mac as a FILE URL
# («class furl») into an ephemeral shared-pasteboard container — macOS purges
# it the instant the Mac clipboard changes. If we checked the Linux side first
# while it was busy (typing, selecting, clipboard managers), our push would
# stomp the furl before it was ever ferried. So each tick fetches the Mac
# fingerprint FIRST and ferries a fresh furl BEFORE any local push.
#
# Everything is read through ucwatch on the Mac, which refuses items marked as
# secret. Without a live ucwatch nothing is synced: there is no unguarded path.
#
# SECRETS: items marked by a password manager never cross, in either direction.
# A clipboard that gets cleared on Linux stays cleared.
#
# OBSERVABILITY: every ferry / error / offline transition is logged to the
# journal (`journalctl --user -u clipsync -f`); a health snapshot lives in
# $STATE_DIR/status (`clipsync-status`); incoming images toast; the last
# incoming image is kept at $STATE_DIR/remote.png (`clipsync-restore-image`).
#
# Works with any clipboard manager, or none. Nothing here depends on one.

set -u
umask 077

# ---------- configuration ----------
# ~/.config/clipsync/config is a shell fragment. Environment variables win.
CONFIG="${CLIPSYNC_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/clipsync/config}"
if [[ -r "$CONFIG" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG"
fi
MAC_HOST="${MAC_HOST:-}"                  # ssh host alias of the Mac (required)
# Pin UTF-8 on the Mac side: a bare `ssh mac pbcopy|pbpaste` runs with no LANG
# unless the SSH client forwards one, which makes pbpaste/pbcopy fall back to
# MacRoman and mangle non-ASCII text (emoji, dashes, curly quotes).
MAC_LOCALE="${MAC_LOCALE:-en_US.UTF-8}"
POLL_SECS="${POLL_SECS:-0.5}"             # seconds between ticks
EMPTY_MAX_RETRIES="${EMPTY_MAX_RETRIES:-6}" # max retries on unchanged non-busy empty/42 Mac clip before skipping
HEARTBEAT_SECS="${HEARTBEAT_SECS:-30}"    # status file refresh interval (independent of POLL_SECS)
OFFLINE_BACKOFF_SECS="${OFFLINE_BACKOFF_SECS:-2}"
SSH_TIMEOUT_SECS="${SSH_TIMEOUT_SECS:-30}" # includes remote commands, not just connecting
CLIP_READ_TIMEOUT_SECS="${CLIP_READ_TIMEOUT_SECS:-3}"
IMG_BACKOFF_SECS="${IMG_BACKOFF_SECS:-60}"  # pause PNG reads this long after one fails
MAX_BYTES="${MAX_BYTES:-67108864}"        # 64MB — never silently drop a photo
MAX_EDGE="${MAX_EDGE:-2560}"              # downscale phone photos to this long edge (0 = off)
TOAST="${TOAST:-1}"                       # notify-send when an image arrives
SELF_HOST="${CLIPSYNC_HOST_ID:-${HOSTNAME%%.*}}"

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/clipsync"
# Local image copies stay in RAM, never on disk.
RUN_DIR="${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is not set}/clipsync"
mkdir -p "$STATE_DIR" "$RUN_DIR"
# Shared with clipsync-peer, which writes it to stop sync loops: do not move it.
LAST_HASH_FILE="$STATE_DIR/last.sha"
STATUS_FILE="$STATE_DIR/status"
IMG_TMP="$STATE_DIR/remote.png"
LOCAL_IMG_TMP="$RUN_DIR/local.png"
LOCAL_STAMP_FILE="$RUN_DIR/local.stamp"
STAMP_WATCHER_PID=""
LAST_HANDLED_STAMP_MS=0
SELF_WL_COPY_MS=0
STAMP_DEBOUNCE_MS=2000
REMOTE_INFO_CACHE=""
REMOTE_INFO_VALID=0
FURL_PATH_CACHE=""   # furl fingerprint = the file PATH (unique per UC copy), NOT the info length
REMOTE_SKIP_KEY=""   # cc:<n> or info:<sig> of a settled empty/unready Mac generation to skip
EMPTY_RETRY_KEY=""
EMPTY_RETRY_COUNT=0
IMG_BACKOFF_UNTIL=0  # $SECONDS before which a failed local PNG is not re-requested
WL_ERR_COUNT=0       # consecutive Wayland connect errors before exiting for systemd restart
LAST_STATUS_SECS=0
ONLINE=1
STARTING=1           # until the first successful look at the local clipboard
AGENT_OK=1           # 0 while ucwatch on the Mac is missing or stale
TICKS=0

ts()         { date '+%Y-%m-%dT%H:%M:%S%z'; }
log()        { printf '%s %s\n' "$(ts)" "$*" >&2; }
hash_stdin() { sha256sum | cut -d' ' -f1; }
last_hash()  { cat "$LAST_HASH_FILE" 2>/dev/null || echo "none"; }

if [[ -z "$MAC_HOST" ]]; then
    log "MAC_HOST is not set. Put  MAC_HOST=<ssh alias of your Mac>  in $CONFIG"
    exit 78
fi
for dep in wl-copy wl-paste ssh sha256sum basenc timeout; do
    command -v "$dep" >/dev/null 2>&1 || { log "missing dependency: $dep"; exit 69; }
done

SSH=(timeout --foreground --kill-after=2 "$SSH_TIMEOUT_SECS" ssh
    -o ConnectTimeout=3 -o ConnectionAttempts=1
    -o ServerAliveInterval=3 -o ServerAliveCountMax=2
    -o BatchMode=yes "$MAC_HOST")
# A lazy Wayland offer can also stop answering while its application is still
# alive. Never let a local clipboard read block the next iPhone/Mac poll.
WL_PASTE=(timeout --foreground --kill-after=1 "$CLIP_READ_TIMEOUT_SECS" wl-paste)
# The Mac LaunchAgent com.clipsync.ucpull runs ~/bin/ucwatch, which publishes
# NSPasteboard.changeCount to ~/Library/Caches/clipsync/cc (on change and every
# 2s) and holds "busy" there while materializing an incoming Universal Clipboard
# item. A missing or stale count means the agent is not running: sync pauses.
# Expanded by the remote Mac shell only.
# shellcheck disable=SC2016
MAC_CC_PROBE='d="$HOME/Library/Caches/clipsync"; f="$d/cc"; b="$d/busy"; o="$d/origin"; now=$(date +%s); busy=0; if [ -f "$b" ]; then bm=$(stat -f %m "$b" 2>/dev/null || echo 0); [ $((now - bm)) -lt 15 ] && busy=1; fi; oh=apple; ots=0; occ=""; ohost=""; otime=0; if [ -r "$o" ]; then read -r occ ohost otime < "$o" 2>/dev/null || true; fi; if c=$(cat "$f" 2>/dev/null) && m=$(stat -f %m "$f" 2>/dev/null); then [ "$c" = "$occ" ] && [ -n "$ohost" ] && { oh="$ohost"; ots="${otime:-0}"; }; echo "$c $m $now $busy $oh $ots"; else echo "none 0 $now $busy apple 0"; fi'
REMOTE_CC_CACHE=""
OSA_FURL_PATH="osascript -e 'POSIX path of (the clipboard as «class furl»)'"
# Guarded Mac-side writers: refuse to overwrite (exit 42) whenever Universal
# Clipboard is busy or the live Mac changeCount already moved past EXPECTED_CC.
# On success, stamp the origin file only if changeCount advanced by exactly 1,
# and print the new changeCount.
# Expanded by the remote Mac shell only.
# shellcheck disable=SC2016
MAC_SET_TEXT_CMD='"$HOME/bin/ucwatch" --guard "$EXPECTED_CC" </dev/null || exit 42; LC_ALL="$MAC_LOCALE" pbcopy || exit 1; new_cc=$("$HOME/bin/ucwatch" --cc </dev/null 2>/dev/null || true); if [ -n "$new_cc" ] && [ "$new_cc" = "$((EXPECTED_CC + 1))" ]; then o="$HOME/Library/Caches/clipsync/origin"; printf "%s %s %s\n" "$new_cc" "${CLIP_ORIGIN:-linux}" "${CLIP_TS_MS:-0}" > "$o.$$" && mv -f "$o.$$" "$o"; fi; printf "%s\n" "$new_cc"; /usr/bin/caffeinate -u -t 1 </dev/null >/dev/null 2>&1 &'
# Expanded by the remote Mac shell only.
# shellcheck disable=SC2016
MAC_SET_PNG_CMD='d=$(mktemp -d /tmp/.clipsync.XXXXXX) || exit 1; t="$d/in.png"; cat > "$t" || { rm -rf "$d"; exit 1; }; if ! "$HOME/bin/ucwatch" --guard "$EXPECTED_CC" </dev/null; then rm -rf "$d"; exit 42; fi; if ! osascript -e "on run argv" -e "set the clipboard to (read (POSIX file (item 1 of argv)) as «class PNGf»)" -e "end run" -- "$t" </dev/null >/dev/null; then rm -rf "$d"; exit 1; fi; rm -rf "$d"; new_cc=$("$HOME/bin/ucwatch" --cc </dev/null 2>/dev/null || true); if [ -n "$new_cc" ] && [ "$new_cc" = "$((EXPECTED_CC + 1))" ]; then o="$HOME/Library/Caches/clipsync/origin"; printf "%s %s %s\n" "$new_cc" "${CLIP_ORIGIN:-linux}" "${CLIP_TS_MS:-0}" > "$o.$$" && mv -f "$o.$$" "$o"; fi; printf "%s\n" "$new_cc"; /usr/bin/caffeinate -u -t 1 </dev/null >/dev/null 2>&1 &'

# Prints native:furl|PNGf|utf8|concealed|unsupported.
# Status 42 means the item changed or is still being downloaded.
remote_kind() {
    local rc=0
    "${SSH[@]}" "\"\$HOME/bin/ucwatch\" --kind $remote_cc" 2>/dev/null || rc=$?
    (( rc == 64 )) || return "$rc"
    echo native:unsupported
}

fetch_remote_native() { "${SSH[@]}" "\"\$HOME/bin/ucwatch\" --read $remote_cc" 2>/dev/null; }

# Password managers (1Password, KeePassXC, ...) add this type to what they copy.
is_sensitive() { [[ "$1" == *x-kde-passwordManagerHint* ]]; }

# The types and the content are two separate reads, so a password can land in
# between. Look again after reading: unreadable or marked means do not send.
local_became_sensitive() {
    local types
    types=$("${WL_PASTE[@]}" --list-types 2>/dev/null) || return 0
    is_sensitive "$types"
}

# Bash command substitution strips trailing newlines. Append a sentinel on
# success only, so a timed-out read can never be sent back as truncated text.
read_text() {
    local LC_ALL=C value
    value=$("$@" 2>/dev/null && printf .) || return $?
    REPLY=${value%.}
    text_bytes=${#REPLY}
}

# Resolve the furl on the Mac clipboard and emit PNG bytes to stdout. Phone
# photos are 12-48 megapixels; as PNG that is 30-60MB — slow to move, too big
# for most history managers' thumbnails, a brick to paste. A clipboard photo
# does not need that, so the long edge is capped at MAX_EDGE (sips -Z keeps
# aspect and never upscales). Full resolution stays on the phone.
fetch_remote_furl_png() {
    "${SSH[@]}" "EXPECTED_CC='$remote_cc' MAX_EDGE=$MAX_EDGE bash -s" 2>/dev/null <<'RSCRIPT'
p=$(osascript -e 'POSIX path of (the clipboard as «class furl»)' 2>/dev/null)
[ -n "$p" ] && [ -f "$p" ] || exit 1
case "$(file -b "$p" 2>/dev/null)" in
    PNG*|JPEG*|TIFF*|GIF*|*HEIC*|*HEIF*|*AVIF*|*Web/P*|*image*|*Image*) ;;
    *) exit 2 ;;
esac
d=$(mktemp -d /tmp/.clipsync_conv.XXXXXX) || exit 3
trap 'rm -rf "$d"' EXIT
out="$d/conv.png"
w=$(sips -g pixelWidth "$p" 2>/dev/null | awk '/pixelWidth:/{print $2}')
h=$(sips -g pixelHeight "$p" 2>/dev/null | awk '/pixelHeight:/{print $2}')
if [ "${MAX_EDGE:-0}" -gt 0 ] && { [ "${w:-0}" -gt "$MAX_EDGE" ] || [ "${h:-0}" -gt "$MAX_EDGE" ]; }; then
    sips -Z "$MAX_EDGE" -s format png "$p" --out "$out" >/dev/null 2>&1 || exit 3
else
    sips -s format png "$p" --out "$out" >/dev/null 2>&1 || exit 3
fi
if [ -n "$EXPECTED_CC" ]; then
    "$HOME/bin/ucwatch" --guard "$EXPECTED_CC" </dev/null || exit 42
fi
cat "$out"
RSCRIPT
}

# Local clipboard timestamp in UTC ms when clipsync-peer is installed (0 otherwise).
local_clip_ms() {
    local f="${XDG_STATE_HOME:-$HOME/.local/state}/clipsync-peer/clip.ts" ns
    ns=$(cat "$f" 2>/dev/null || true)
    if [[ "$ns" =~ ^[0-9]{13,}$ ]]; then
        echo "${ns%??????}"
    else
        echo 0
    fi
}

# Watch Wayland selection changes so re-copying the exact same content on Linux
# still refreshes the Mac pasteboard (and Apple's 2-minute Universal Clipboard
# advertisement window). Drains stdin to /dev/null and stores only a timestamp.
stop_stamp_watcher() {
    if [[ -n "${STAMP_WATCHER_PID:-}" ]]; then
        kill "$STAMP_WATCHER_PID" 2>/dev/null || true
        wait "$STAMP_WATCHER_PID" 2>/dev/null || true
        STAMP_WATCHER_PID=""
    fi
}

start_stamp_watcher() {
    stop_stamp_watcher
    [[ -n "${WAYLAND_DISPLAY:-}" ]] || return 0
    rm -f "$LOCAL_STAMP_FILE" "${LOCAL_STAMP_FILE}.tmp"
    SELF_WL_COPY_MS=$(date +%s%3N)
    wl-paste --watch sh -c 'date +%s%3N > "$1.tmp" && mv -f "$1.tmp" "$1"; cat >/dev/null' _ "$LOCAL_STAMP_FILE" >/dev/null 2>&1 &
    STAMP_WATCHER_PID=$!
}

trap stop_stamp_watcher EXIT

local_stamp_ms() {
    local v
    v=$(cat "$LOCAL_STAMP_FILE" 2>/dev/null || true)
    if [[ "$v" =~ ^[0-9]{13,}$ ]]; then
        echo "$v"
    else
        echo 0
    fi
}

last_sha_mtime_ms() {
    local s
    s=$(stat -c %Y "$LAST_HASH_FILE" 2>/dev/null || echo 0)
    if [[ "$s" =~ ^[0-9]+$ ]] && (( s > 0 )); then
        echo $(( s * 1000 ))
    else
        echo 0
    fi
}

mark_local_stamp_handled() {
    local st now_ms
    st=$(local_stamp_ms)
    now_ms=$(date +%s%3N)
    (( st > LAST_HANDLED_STAMP_MS )) && LAST_HANDLED_STAMP_MS=$st
    (( now_ms > LAST_HANDLED_STAMP_MS )) && LAST_HANDLED_STAMP_MS=$now_ms
}

# True when a fresh local Wayland copy happened that was NOT caused by our own
# mac->linux wl-copy, startup's initial --watch fire, or a peer delivery that
# updated last.sha right before wl-copy.
is_fresh_local_copy() {
    local st mtime_ms
    st=$(local_stamp_ms)
    (( st > 0 && st > LAST_HANDLED_STAMP_MS )) || return 1
    if (( st <= SELF_WL_COPY_MS + STAMP_DEBOUNCE_MS )); then
        LAST_HANDLED_STAMP_MS=$st
        return 1
    fi
    mtime_ms=$(last_sha_mtime_ms)
    if (( mtime_ms > 0 && st <= mtime_ms + STAMP_DEBOUNCE_MS )); then
        LAST_HANDLED_STAMP_MS=$st
        return 1
    fi
    return 0
}

# Check whether the live local clipboard already holds a given hash (prevents
# redundant wl-copy / duplicate toasts when multiple Linux peers sync with the Mac).
local_matches_hash() {
    local kind="$1" want="$2" cur_h cur_size REPLY text_bytes
    if [[ "$kind" == image ]]; then
        [[ "${local_types:-}" == *image/png* ]] || return 1
        (( SECONDS >= IMG_BACKOFF_UNTIL )) || return 1
        "${WL_PASTE[@]}" --type image/png > "$LOCAL_IMG_TMP" 2>/dev/null || return 1
        cur_size=$(stat -c%s "$LOCAL_IMG_TMP" 2>/dev/null || echo 0)
        (( cur_size > 0 )) || return 1
        cur_h=$(hash_stdin < "$LOCAL_IMG_TMP")
        [[ "$cur_h" == "$want" ]]
    else
        [[ -n "${local_types:-}" && "${local_types:-}" != *image/png* ]] || return 1
        read_text "${WL_PASTE[@]}" --no-newline --type text || return 1
        cur_h=$(printf %s "$REPLY" | hash_stdin)
        [[ "$cur_h" == "$want" ]]
    fi
}

push_text_to_mac() {
    local ts_ms
    ts_ms=$(date +%s%3N)
    "${SSH[@]}" "export EXPECTED_CC='$remote_cc' CLIP_ORIGIN='$SELF_HOST' CLIP_TS_MS='$ts_ms' MAC_LOCALE='$MAC_LOCALE'; $MAC_SET_TEXT_CMD" 2>/dev/null
}

push_png_to_mac() {
    local ts_ms
    ts_ms=$(date +%s%3N)
    "${SSH[@]}" "export EXPECTED_CC='$remote_cc' CLIP_ORIGIN='$SELF_HOST' CLIP_TS_MS='$ts_ms'; $MAC_SET_PNG_CMD" 2>/dev/null
}

# An unrelated phone copy can land between pbcopy and the change-count read.
# Acknowledge only our own single increment. Never cache a later generation.
track_push() {
    REMOTE_INFO_CACHE=""
    REMOTE_INFO_VALID=0
    if [[ -n "$remote_cc" && "$1" =~ ^[0-9]+$ ]] && (( $1 == remote_cc + 1 )); then
        REMOTE_CC_CACHE="$1"
        REMOTE_INFO_VALID=1
    fi
}

# Health snapshot: epoch state(online|offline) lastdir lastkind lastbytes ticks
write_status() {
    printf '%s %s %s %s %s %s\n' \
        "$(date +%s)" "$1" "${2:-none}" "${3:-none}" "${4:-0}" "$TICKS" > "$STATUS_FILE"
    LAST_STATUS_SECS=$SECONDS
}

dims()    { command -v magick >/dev/null 2>&1 && magick identify -format '%wx%h' "$1" 2>/dev/null || true; }
toast_image() {
    [[ "$TOAST" == 1 ]] && command -v notify-send >/dev/null 2>&1 || return 0
    notify-send -a clipsync -t 4000 "📱 Clipboard image arrived" "$(( $1 / 1024 )) KB — paste now" 2>/dev/null || true
}
toast_skip() {
    [[ "$TOAST" == 1 ]] && command -v notify-send >/dev/null 2>&1 || return 0
    notify-send -a clipsync -u critical -t 8000 "📱 Photo too large" "$(( $1 / 1048576 )) MB exceeds the $(( MAX_BYTES / 1048576 )) MB cap — not copied" 2>/dev/null || true
}

# Build a stable key for the current remote clipboard generation.
remote_gen_key() {
    if [[ -n "${remote_cc:-}" ]]; then
        printf 'cc:%s' "$remote_cc"
    elif [[ -n "${remote_info:-}" ]]; then
        printf 'info:%s' "$remote_info"
    else
        printf 'info:unknown'
    fi
}

reset_remote_retry() {
    EMPTY_RETRY_KEY=""
    EMPTY_RETRY_COUNT=0
}

# Bound retries on an unchanged, non-busy remote generation so a settled empty
# promise (e.g. a 0-byte iOS/Mac rich pasteboard item) skips cleanly instead of
# wedging all Linux->Mac sync forever in REMOTE-FIRST.
remote_retry_exhausted() {
    local key="$1"
    if [[ "$key" == "$EMPTY_RETRY_KEY" ]]; then
        EMPTY_RETRY_COUNT=$((EMPTY_RETRY_COUNT + 1))
    else
        EMPTY_RETRY_KEY="$key"
        EMPTY_RETRY_COUNT=1
    fi
    (( EMPTY_RETRY_COUNT >= EMPTY_MAX_RETRIES )) || return 1
    log "WARN mac ${key} could not be read after ${EMPTY_MAX_RETRIES} tries — skipping until Mac clipboard changes"
    REMOTE_SKIP_KEY="$key"
    REMOTE_INFO_CACHE="empty"
    REMOTE_INFO_VALID=1
    [[ -n "${remote_cc:-}" ]] && REMOTE_CC_CACHE="$remote_cc"
    reset_remote_retry
    return 0
}

went_offline() {
    if (( ONLINE )); then log "$MAC_HOST UNREACHABLE — backing off ${OFFLINE_BACKOFF_SECS}s"; fi
    ONLINE=0
    REMOTE_INFO_CACHE=""
    REMOTE_INFO_VALID=0
    FURL_PATH_CACHE=""
    REMOTE_CC_CACHE=""
    REMOTE_SKIP_KEY=""
    reset_remote_retry
    write_status offline "${LAST_DIR:-none}" "${LAST_KIND:-none}" "${LAST_BYTES:-0}"
    sleep "$OFFLINE_BACKOFF_SECS"
}
mark_online() {
    if (( ! ONLINE || TICKS == 1 || SECONDS - LAST_STATUS_SECS >= HEARTBEAT_SECS )); then
        write_status online "$LAST_DIR" "$LAST_KIND" "$LAST_BYTES"
    fi
    if (( ! ONLINE )); then log "$MAC_HOST reachable again — sync resumed"; fi
    ONLINE=1
}

LAST_DIR=none; LAST_KIND=none; LAST_BYTES=0
record() { LAST_DIR="$1"; LAST_KIND="$2"; LAST_BYTES="$3"; write_status online "$1" "$2" "$3"; }

# Ferry a fresh furl (phone photo) Mac -> Linux. Uses $last from the caller.
# Returns 0 when handled (synced, duplicate, non-image file, or over-cap skipped);
# returns 1 on transient failure so caches stay unset and the next tick retries.
ferry_furl() {
    local part="${IMG_TMP}.part" rc=0 size remote_h
    fetch_remote_furl_png > "$part" || rc=$?
    if (( rc == 2 )); then
        rm -f "$part"
        return 0
    elif (( rc != 0 )); then
        rm -f "$part"
        log "WARN furl-image fetch failed (rc=$rc)"
        (( rc == 255 )) && return 255
        return 1
    fi
    size=$(stat -c%s "$part" 2>/dev/null || echo 0)
    if (( size <= 0 )); then
        rm -f "$part"
        log "WARN furl-image fetch returned 0B — will retry"
        return 1
    elif (( size > MAX_BYTES )); then
        rm -f "$part"
        log "SKIP furl-image ${size}B exceeds ${MAX_BYTES}B cap"
        toast_skip "$size"
        return 0
    fi
    remote_h=$(hash_stdin < "$part")
    if [[ "$remote_h" == "$last" && "$fresh_apple" == 0 ]] || local_matches_hash image "$remote_h"; then
        mv -f "$part" "$IMG_TMP"
        echo "$remote_h" > "$LAST_HASH_FILE"
        return 0
    fi
    if wl-copy --type image/png < "$part"; then
        SELF_WL_COPY_MS=$(date +%s%3N)
        mv -f "$part" "$IMG_TMP"
        echo "$remote_h" > "$LAST_HASH_FILE"
        record 'mac->linux' image "$size"
        log "mac->linux furl-image ${size}B $(dims "$IMG_TMP")"
        toast_image "$size"
        return 0
    else
        rm -f "$part"
        log "ERROR wl-copy (furl-image) failed — will retry"
        return 1
    fi
}

log "clipsync started (mac=$MAC_HOST poll=${POLL_SECS}s max_edge=${MAX_EDGE} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset})"
write_status connecting none none 0
start_stamp_watcher

while :; do
    TICKS=$((TICKS + 1))
    last=$(last_hash)

    if local_types=$("${WL_PASTE[@]}" --list-types 2>"$STATE_DIR/.wlerr"); then
        WL_ERR_COUNT=0
    else
        local_types=""
        local_err=$(cat "$STATE_DIR/.wlerr" 2>/dev/null)
        if [[ "$local_err" == *[Ww]ayland* || "$local_err" == *connect* ]]; then
            WL_ERR_COUNT=$((WL_ERR_COUNT + 1))
            if command -v systemctl >/dev/null 2>&1; then
                new_wd=$(systemctl --user show-environment 2>/dev/null | sed -n 's/^WAYLAND_DISPLAY=//p')
                if [[ -n "$new_wd" && "$new_wd" != "${WAYLAND_DISPLAY:-}" && -S "${XDG_RUNTIME_DIR:-/run/user/$UID}/$new_wd" ]]; then
                    log "INFO adopting refreshed WAYLAND_DISPLAY=$new_wd (was ${WAYLAND_DISPLAY:-unset})"
                    export WAYLAND_DISPLAY="$new_wd"
                    start_stamp_watcher
                    if local_types=$("${WL_PASTE[@]}" --list-types 2>"$STATE_DIR/.wlerr"); then
                        WL_ERR_COUNT=0
                    else
                        local_types=""
                    fi
                fi
            fi
            if (( WL_ERR_COUNT > 0 )); then
                log "ERROR wl-paste cannot reach Wayland (WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset}, count=${WL_ERR_COUNT}): $local_err"
                if (( WL_ERR_COUNT >= 5 )); then
                    log "FATAL Wayland unreachable for ${WL_ERR_COUNT} ticks — exiting for systemd restart"
                    exit 1
                fi
                sleep "$POLL_SECS"
                continue
            fi
        else
            WL_ERR_COUNT=0
        fi
    fi
    # Restarting the service kills the wl-copy that owned the clipboard, so an
    # empty clipboard at startup is refilled from the Mac. Later on, empty
    # means somebody cleared it (password managers do, on a timer): leave it so.
    if [[ -z "$local_types" ]] && (( STARTING )); then
        rm -f "$LAST_HASH_FILE"
        last=none
        REMOTE_INFO_CACHE=""
        REMOTE_INFO_VALID=0
        FURL_PATH_CACHE=""
        REMOTE_CC_CACHE=""
    fi
    STARTING=0

    # ---------- 0. Mac fingerprint, once per tick ----------
    remote_ok=0; remote_same=0; remote_cc=""; remote_busy=0
    remote_origin="apple"; remote_origin_ms=0
    if cc_line=$("${SSH[@]}" "$MAC_CC_PROBE" 2>/dev/null); then
        read -r cc_val cc_mtime cc_now cc_busy cc_origin cc_origin_ms <<<"$cc_line"
        [[ "${cc_busy:-0}" == "1" ]] && remote_busy=1
        [[ -n "${cc_origin:-}" ]] && remote_origin="$cc_origin"
        [[ "${cc_origin_ms:-0}" =~ ^[0-9]+$ ]] && remote_origin_ms="$cc_origin_ms"
        if (( remote_busy )); then
            # ucwatch is actively materializing an incoming Universal Clipboard item.
            # Pause briefly and never push Linux->Mac while busy.
            REMOTE_SKIP_KEY=""
            reset_remote_retry
            mark_online
            sleep 0.1
            continue
        fi
        if [[ $cc_val =~ ^[0-9]+$ && $cc_mtime =~ ^[0-9]+$ && $cc_now =~ ^[0-9]+$ ]] && (( cc_now - cc_mtime <= 6 )); then
            remote_cc=$cc_val
        fi
        if [[ -z $remote_cc ]]; then
            # Only ucwatch can tell a password from ordinary text. Fail closed.
            if (( AGENT_OK )); then log "ucwatch is not running on $MAC_HOST — sync paused (run mac/install-mac.sh)"; fi
            AGENT_OK=0
            write_status no-agent "$LAST_DIR" "$LAST_KIND" "$LAST_BYTES"
            sleep "$OFFLINE_BACKOFF_SECS"
            continue
        fi
        if (( ! AGENT_OK )); then log "ucwatch is back — sync resumed"; write_status online "$LAST_DIR" "$LAST_KIND" "$LAST_BYTES"; fi
        AGENT_OK=1
        if [[ -n $remote_cc && -n "$REMOTE_SKIP_KEY" && "$REMOTE_SKIP_KEY" == cc:* && "cc:$remote_cc" != "$REMOTE_SKIP_KEY" ]]; then
            REMOTE_SKIP_KEY=""
        fi
        if [[ -n $remote_cc && "cc:$remote_cc" == "$REMOTE_SKIP_KEY" ]]; then
            remote_info="empty"; mark_online; remote_ok=1; remote_same=1
        elif [[ -n $remote_cc && $remote_cc == "$REMOTE_CC_CACHE" ]] && (( REMOTE_INFO_VALID )); then
            remote_info=$REMOTE_INFO_CACHE; mark_online; remote_ok=1; remote_same=1
        else
            kind_rc=0
            remote_info=$(remote_kind) || kind_rc=$?
            if (( kind_rc == 0 )); then
                mark_online; remote_ok=1
                if [[ -n "$REMOTE_SKIP_KEY" && "info:$remote_info" == "$REMOTE_SKIP_KEY" && -z "$remote_cc" ]]; then
                    remote_info="empty"; remote_same=1
                elif [[ -n "$REMOTE_SKIP_KEY" && "$REMOTE_SKIP_KEY" == info:* && "info:$remote_info" != "$REMOTE_SKIP_KEY" ]]; then
                    REMOTE_SKIP_KEY=""
                fi
            elif (( kind_rc == 42 )); then
                mark_online
                if [[ -n "$remote_cc" ]] && remote_retry_exhausted "cc:$remote_cc"; then
                    remote_info="empty"; remote_ok=1; remote_same=1
                else
                    sleep 0.2
                    continue
                fi
            fi
        fi
    fi

    if (( ! remote_ok )); then
        went_offline
        continue
    fi

    # ---------- 1. REMOTE-FIRST: any Mac/iPhone change beats a local push ----------
    # Whenever the Mac pasteboard moved since our last tick, ferry it (furl photo,
    # direct image, or text) BEFORE checking Linux->Mac so pending local activity
    # never stomps an incoming iPhone copy.
    if (( ! remote_same )); then
        # Recopying the same bytes on the phone is a new copy. A pending
        # local change must not win just because the last hash still matches.
        fresh_apple=0
        if [[ "$remote_origin" == apple && -n "$remote_cc" && -n "$REMOTE_CC_CACHE" && "$remote_cc" != "$REMOTE_CC_CACHE" ]]; then
            fresh_apple=1
        fi
        skip_stale_peer=0
        if [[ "$remote_origin" != "apple" && "$remote_origin_ms" -gt 0 ]]; then
            local_ms=$(local_clip_ms)
            if (( local_ms > 0 && remote_origin_ms <= local_ms )); then
                skip_stale_peer=1
                REMOTE_INFO_CACHE="$remote_info"
                REMOTE_INFO_VALID=1
                [[ -n "$remote_cc" ]] && REMOTE_CC_CACHE="$remote_cc"
            fi
        fi

        if (( ! skip_stale_peer )); then
            remote_cache_ok=1
            remote_applied=0
            if [[ "$remote_info" == native:concealed ]]; then
                log "SKIP mac->linux item marked as secret"
                FURL_PATH_CACHE=""
                REMOTE_INFO_CACHE="$remote_info"
            elif [[ "$remote_info" == native:unsupported ]]; then
                # Types can show up late; retry a few times, then move on.
                FURL_PATH_CACHE=""
                remote_retry_exhausted "$(remote_gen_key)" || remote_cache_ok=0
            elif [[ "$remote_info" == *furl* ]]; then
                # `clipboard info` for a furl is only "«class furl», <length>" —
                # consecutive iPhone photos (IMG_6829.png, IMG_6830.png) collide on
                # length. Fingerprint on the resolved PATH (fresh UUID per UC copy).
                furl_path=$("${SSH[@]}" "$OSA_FURL_PATH" 2>/dev/null || true)
                if [[ -z "$furl_path" ]]; then
                    remote_retry_exhausted "$(remote_gen_key)" || remote_cache_ok=0
                elif [[ "$furl_path" != "$FURL_PATH_CACHE" || "$fresh_apple" == 1 ]]; then
                    log "phone file URL detected"
                    read_rc=0
                    ferry_furl || read_rc=$?
                    if (( read_rc == 0 )); then
                        FURL_PATH_CACHE="$furl_path"
                        REMOTE_INFO_CACHE="$remote_info"
                        remote_applied=1
                    elif (( read_rc == 255 )); then
                        went_offline
                        continue
                    else
                        remote_retry_exhausted "$(remote_gen_key)" || remote_cache_ok=0
                    fi
                else
                    REMOTE_INFO_CACHE="$remote_info"
                fi
            elif [[ "$remote_info" == native:PNGf ]]; then
                FURL_PATH_CACHE=""
                # Direct image on the Mac clipboard: fetch whenever changeCount moved.
                if [[ -n "$remote_cc" || "$remote_info" != "$REMOTE_INFO_CACHE" ]]; then
                    part="${IMG_TMP}.part"
                    read_rc=0
                    fetch_remote_native > "$part" || read_rc=$?
                    if (( read_rc == 0 )); then
                        size=$(stat -c%s "$part" 2>/dev/null || echo 0)
                        if (( size > 0 && size <= MAX_BYTES )); then
                            remote_h=$(hash_stdin < "$part")
                            if [[ "$remote_h" == "$last" && "$fresh_apple" == 0 ]]; then
                                mv -f "$part" "$IMG_TMP"
                                REMOTE_INFO_CACHE="$remote_info"
                            elif local_matches_hash image "$remote_h"; then
                                mv -f "$part" "$IMG_TMP"
                                echo "$remote_h" > "$LAST_HASH_FILE"
                                REMOTE_INFO_CACHE="$remote_info"
                                remote_applied=1
                            elif wl-copy --type image/png < "$part"; then
                                SELF_WL_COPY_MS=$(date +%s%3N)
                                mv -f "$part" "$IMG_TMP"
                                echo "$remote_h" > "$LAST_HASH_FILE"
                                record 'mac->linux' image "$size"
                                log "mac->linux image ${size}B"
                                toast_image "$size"
                                REMOTE_INFO_CACHE="$remote_info"
                                remote_applied=1
                            else
                                rm -f "$part"
                                remote_cache_ok=0
                                log "ERROR wl-copy (image) failed — will retry"
                            fi
                        elif (( size > MAX_BYTES )); then
                            rm -f "$part"
                            log "SKIP mac->linux image ${size}B exceeds ${MAX_BYTES}B cap"
                            toast_skip "$size"
                            REMOTE_INFO_CACHE="$remote_info"
                            remote_applied=1
                        else
                            rm -f "$part"
                            remote_retry_exhausted "$(remote_gen_key)" || remote_cache_ok=0
                        fi
                    elif (( read_rc == 255 )); then
                        rm -f "$part"
                        went_offline
                        continue
                    else
                        rm -f "$part"
                        log "WARN mac->linux image fetch failed (rc=$read_rc)"
                        remote_retry_exhausted "$(remote_gen_key)" || remote_cache_ok=0
                    fi
                fi
            else
                FURL_PATH_CACHE=""
                read_rc=0
                read_text fetch_remote_native || read_rc=$?
                if (( read_rc == 0 )); then
                    remote_clip=$REPLY
                    if (( text_bytes == 0 )) && [[ "$remote_info" == *utf8* ]]; then
                        # A promised text item can temporarily return no bytes.
                        if remote_retry_exhausted "$(remote_gen_key)"; then
                            remote_cache_ok=1
                        else
                            remote_cache_ok=0
                        fi
                    elif (( text_bytes > MAX_BYTES )); then
                        reset_remote_retry
                        log "SKIP mac->linux text ${text_bytes}B exceeds ${MAX_BYTES}B cap"
                        remote_applied=1
                    elif (( text_bytes > 0 )); then
                        reset_remote_retry
                        REMOTE_SKIP_KEY=""
                        remote_h=$(printf %s "$remote_clip" | hash_stdin)
                        if [[ "$remote_h" != "$last" || "$fresh_apple" == 1 ]]; then
                            if local_matches_hash text "$remote_h"; then
                                echo "$remote_h" > "$LAST_HASH_FILE"
                                remote_applied=1
                            elif printf %s "$remote_clip" | wl-copy --type text/plain; then
                                SELF_WL_COPY_MS=$(date +%s%3N)
                                echo "$remote_h" > "$LAST_HASH_FILE"
                                record 'mac->linux' text "$text_bytes"
                                log "mac->linux text"
                                remote_applied=1
                            else
                                remote_cache_ok=0
                                log "ERROR wl-copy (text) failed — will retry"
                            fi
                        fi
                    fi
                    (( remote_cache_ok )) && [[ -z "$REMOTE_SKIP_KEY" ]] && REMOTE_INFO_CACHE="$remote_info"
                elif (( read_rc == 42 )); then
                    if remote_retry_exhausted "$(remote_gen_key)"; then
                        remote_cache_ok=1
                    else
                        sleep 0.2
                        continue
                    fi
                else
                    remote_cache_ok=0
                    went_offline
                    continue
                fi
            fi

            (( ONLINE && remote_cache_ok )) && {
                REMOTE_INFO_VALID=1
                [[ -n "$remote_cc" ]] && REMOTE_CC_CACHE="$remote_cc"
            }
            if (( remote_applied || ! remote_cache_ok )); then
                sleep "$POLL_SECS"
                continue
            fi
        fi
    fi

    # ---------- 2. Local (Linux) side ----------
    fresh_local=0
    if is_fresh_local_copy; then
        fresh_local=1
    fi
    if is_sensitive "${local_types:-}"; then
        (( fresh_local )) && mark_local_stamp_handled
        :   # a password manager's copy stays on this machine
    elif [[ "${local_types:-}" == *image/png* ]]; then
        # The PNG is read in full every tick, so one that will not read (a lazy
        # offer whose owner aborts, e.g. a gliff remote clipboard) is re-requested
        # every second, and the owner raises a "paste failed" toast each time.
        # After a failed or empty read, leave it alone for IMG_BACKOFF_SECS.
        if (( SECONDS >= IMG_BACKOFF_UNTIL )); then
            "${WL_PASTE[@]}" --type image/png > "$LOCAL_IMG_TMP" 2>/dev/null || : > "$LOCAL_IMG_TMP"
            size=$(stat -c%s "$LOCAL_IMG_TMP" 2>/dev/null || echo 0)
            (( size > 0 )) || IMG_BACKOFF_UNTIL=$(( SECONDS + IMG_BACKOFF_SECS ))
        else
            size=0
        fi
        if (( size > 0 && size <= MAX_BYTES )); then
            local_h=$(hash_stdin < "$LOCAL_IMG_TMP")
            last=$(last_hash)
            if [[ "$local_h" != "$last" || "$fresh_local" == 1 ]]; then
                if local_became_sensitive; then
                    mark_local_stamp_handled
                    sleep "$POLL_SECS"
                    continue
                fi
                rc=0
                new_cc=$(push_png_to_mac < "$LOCAL_IMG_TMP") || rc=$?
                if (( rc == 0 )); then
                    echo "$local_h" > "$LAST_HASH_FILE"
                    mark_local_stamp_handled
                    mark_online
                    record 'linux->mac' image "$size"
                    if [[ "$local_h" == "$last" ]]; then
                        log "linux->mac image ${size}B (recopy)"
                    else
                        log "linux->mac image ${size}B"
                    fi
                    track_push "$new_cc"
                elif (( rc == 42 )); then
                    log "linux->mac image deferred (Mac/iPhone clipboard changed concurrently)"
                    REMOTE_INFO_CACHE=""
                    REMOTE_INFO_VALID=0
                    sleep 0.2
                    continue
                else
                    went_offline
                    continue
                fi
                sleep "$POLL_SECS"
                continue
            fi
        fi
    else
        IMG_BACKOFF_UNTIL=0   # the PNG is gone; the next one gets a fresh try
        if read_text "${WL_PASTE[@]}" --no-newline --type text && (( text_bytes > 0 && text_bytes <= MAX_BYTES )); then
            local_clip=$REPLY
            local_h=$(printf %s "$local_clip" | hash_stdin)
            last=$(last_hash)
            if [[ "$local_h" != "$last" || "$fresh_local" == 1 ]]; then
                if local_became_sensitive; then
                    mark_local_stamp_handled
                    sleep "$POLL_SECS"
                    continue
                fi
                rc=0
                new_cc=$(printf %s "$local_clip" | push_text_to_mac) || rc=$?
                if (( rc == 0 )); then
                    echo "$local_h" > "$LAST_HASH_FILE"
                    mark_local_stamp_handled
                    mark_online
                    record 'linux->mac' text "$text_bytes"
                    if [[ "$local_h" == "$last" ]]; then
                        log "linux->mac text (recopy)"
                    else
                        log "linux->mac text"
                    fi
                    track_push "$new_cc"
                elif (( rc == 42 )); then
                    log "linux->mac text deferred (Mac/iPhone clipboard changed concurrently)"
                    REMOTE_INFO_CACHE=""
                    REMOTE_INFO_VALID=0
                    sleep 0.2
                    continue
                else
                    went_offline
                    continue
                fi
                sleep "$POLL_SECS"
                continue
            fi
        fi
    fi

    sleep "$POLL_SECS"
done
