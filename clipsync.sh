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
# Read PNG and UTF-8 directly from the guarded Mac pasteboard. Older agents
# use AppleScript and pbpaste. File URL photos use sips to convert and scale.
#
# OBSERVABILITY: every ferry / error / offline transition is logged to the
# journal (`journalctl --user -u clipsync -f`); a health snapshot lives in
# $STATE_DIR/status (`clipsync-status`); incoming images toast; the last
# incoming image is kept at $STATE_DIR/remote.png (`clipsync-restore-image`).
#
# Works with any clipboard manager, or none. Nothing here depends on one.

set -u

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
SELF_HOST="${CLIPSYNC_HOST_ID:-$(hostname -s 2>/dev/null || hostname)}"

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/clipsync"
mkdir -p "$STATE_DIR"
LAST_HASH_FILE="$STATE_DIR/last.sha"
STATUS_FILE="$STATE_DIR/status"
IMG_TMP="$STATE_DIR/remote.png"
LOCAL_IMG_TMP="${XDG_RUNTIME_DIR:-/tmp}/clipsync-local-${UID}.png"  # RAM tmpfs on Linux; avoids SSD churn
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
OSA_INFO="osascript -e 'clipboard info'"
# The Mac LaunchAgent com.clipsync.ucpull runs ~/bin/ucwatch, which publishes
# NSPasteboard.changeCount to /tmp/.clipsync.cc (on change and every 2s) and
# holds /tmp/.clipsync.busy while materializing an incoming Universal Clipboard
# item. While the count is unchanged and fresh, a tick skips Mac-side osascript
# and pbpaste. A stale or missing file falls back to the every-tick read.
# Expanded by the remote Mac shell only.
# shellcheck disable=SC2016
MAC_CC_PROBE='f=/tmp/.clipsync.cc; b=/tmp/.clipsync.busy; o=/tmp/.clipsync.origin; now=$(date +%s); busy=0; if [ -f "$b" ]; then bm=$(stat -f %m "$b" 2>/dev/null || echo 0); [ $((now - bm)) -lt 15 ] && busy=1; fi; oh=apple; ots=0; osha=none; occ=""; ohost=""; otime=0; ohash=""; if [ -r "$o" ]; then read -r occ ohost otime ohash < "$o" 2>/dev/null || true; fi; if c=$(cat "$f" 2>/dev/null) && m=$(stat -f %m "$f" 2>/dev/null); then [ "$c" = "$occ" ] && [ -n "$ohost" ] && { oh="$ohost"; ots="${otime:-0}"; osha="${ohash:-none}"; }; echo "$c $m $now $busy $oh $ots $osha"; else echo "none 0 $now $busy apple 0 none"; fi'
REMOTE_CC_CACHE=""
OSA_GET_PNG="osascript -e 'the clipboard as «class PNGf»'"
OSA_FURL_PATH="osascript -e 'POSIX path of (the clipboard as «class furl»)'"
# Guarded Mac-side writers: if ucwatch is present and EXPECTED_CC is set, refuse
# to overwrite (exit 42) whenever Universal Clipboard is busy or the live Mac
# changeCount already moved past EXPECTED_CC. On success, stamp /tmp/.clipsync.origin
# only if changeCount advanced by exactly 1, and print the new changeCount.
# Expanded by the remote Mac shell only.
# shellcheck disable=SC2016
MAC_SET_TEXT_CMD='if [ -x "$HOME/bin/ucwatch" ] && [ -n "${EXPECTED_CC:-}" ]; then "$HOME/bin/ucwatch" --guard "$EXPECTED_CC" </dev/null || exit 42; fi; LC_ALL="$MAC_LOCALE" pbcopy || exit 1; if [ -x "$HOME/bin/ucwatch" ]; then new_cc=$("$HOME/bin/ucwatch" --cc </dev/null 2>/dev/null || true); if [ -n "$new_cc" ] && { [ -z "${EXPECTED_CC:-}" ] || [ "$new_cc" = "$((EXPECTED_CC + 1))" ]; }; then tmp="/tmp/.clipsync.origin.$$"; printf "%s %s %s %s\n" "$new_cc" "${CLIP_ORIGIN:-linux}" "${CLIP_TS_MS:-0}" "${CLIP_SHA:-none}" > "$tmp" && mv -f "$tmp" /tmp/.clipsync.origin; fi; printf "%s\n" "$new_cc"; fi; /usr/bin/caffeinate -u -t 1 </dev/null >/dev/null 2>&1 &'
# Expanded by the remote Mac shell only.
# shellcheck disable=SC2016
MAC_SET_PNG_CMD='d=$(mktemp -d /tmp/.clipsync.XXXXXX) || exit 1; t="$d/in.png"; cat > "$t" || { rm -rf "$d"; exit 1; }; if [ -x "$HOME/bin/ucwatch" ] && [ -n "${EXPECTED_CC:-}" ]; then if ! "$HOME/bin/ucwatch" --guard "$EXPECTED_CC" </dev/null; then rm -rf "$d"; exit 42; fi; fi; if ! osascript -e "on run argv" -e "set the clipboard to (read (POSIX file (item 1 of argv)) as «class PNGf»)" -e "end run" -- "$t" </dev/null >/dev/null; then rm -rf "$d"; exit 1; fi; rm -rf "$d"; if [ -x "$HOME/bin/ucwatch" ]; then new_cc=$("$HOME/bin/ucwatch" --cc </dev/null 2>/dev/null || true); if [ -n "$new_cc" ] && { [ -z "${EXPECTED_CC:-}" ] || [ "$new_cc" = "$((EXPECTED_CC + 1))" ]; }; then tmp="/tmp/.clipsync.origin.$$"; printf "%s %s %s %s\n" "$new_cc" "${CLIP_ORIGIN:-linux}" "${CLIP_TS_MS:-0}" "${CLIP_SHA:-none}" > "$tmp" && mv -f "$tmp" /tmp/.clipsync.origin; fi; printf "%s\n" "$new_cc"; fi; /usr/bin/caffeinate -u -t 1 </dev/null >/dev/null 2>&1 &'

# Only old agents and formats without a native reader need AppleScript.
# Status 42 means the item changed or is still being downloaded.
remote_kind() {
    local cmd="$OSA_INFO"
    if [[ -n "$remote_cc" ]]; then
        cmd="if [ -x \"\$HOME/bin/ucwatch\" ]; then
                 \"\$HOME/bin/ucwatch\" --kind $remote_cc
                 rc=\$?
                 [ \"\$rc\" = 64 ] || exit \"\$rc\"
             fi
             $OSA_INFO"
    fi
    "${SSH[@]}" "$cmd" 2>/dev/null
}

fetch_remote_png() {
    if [[ "$remote_info" == native:PNGf ]]; then
        "${SSH[@]}" "\"\$HOME/bin/ucwatch\" --read $remote_cc" 2>/dev/null
    else
        ( set -o pipefail; "${SSH[@]}" "$OSA_GET_PNG" 2>/dev/null \
            | tr -d '\n' \
            | sed -e 's/^«data PNGf//' -e 's/»$//' \
            | basenc --base16 -d 2>/dev/null )
    fi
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
    local ts_ms clip_sha="$1"
    ts_ms=$(date +%s%3N)
    "${SSH[@]}" "export EXPECTED_CC='$remote_cc' CLIP_ORIGIN='$SELF_HOST' CLIP_TS_MS='$ts_ms' CLIP_SHA='$clip_sha' MAC_LOCALE='$MAC_LOCALE'; $MAC_SET_TEXT_CMD" 2>/dev/null
}

push_png_to_mac() {
    local ts_ms clip_sha="$1"
    ts_ms=$(date +%s%3N)
    "${SSH[@]}" "export EXPECTED_CC='$remote_cc' CLIP_ORIGIN='$SELF_HOST' CLIP_TS_MS='$ts_ms' CLIP_SHA='$clip_sha'; $MAC_SET_PNG_CMD" 2>/dev/null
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
    log "WARN mac ${key} returned empty after ${EMPTY_MAX_RETRIES} retries — skipping until Mac clipboard changes"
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
        log "WARN furl-image fetch failed (rc=$rc) — will retry"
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
        mv -f "$part" "$IMG_TMP"
        echo "$remote_h" > "$LAST_HASH_FILE"
        record 'mac->linux' image "$size"
        log "mac->linux furl-image ${size}B ${remote_h:0:12} $(dims "$IMG_TMP")"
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

while :; do
    TICKS=$((TICKS + 1))
    last=$(last_hash)

    # A saved hash is not proof that Wayland still has a clipboard owner.
    # Service restarts and applications exiting can remove that owner while
    # the Mac still has exactly the last synced content. Recover that content
    # instead of suppressing it as a duplicate (including cached images/furls).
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
    if [[ -z "$local_types" ]]; then
        last=none
        REMOTE_INFO_CACHE=""
        REMOTE_INFO_VALID=0
        FURL_PATH_CACHE=""
        REMOTE_CC_CACHE=""
    fi

    # ---------- 0. Mac fingerprint, once per tick ----------
    remote_ok=0; remote_same=0; remote_cc=""; remote_busy=0
    remote_origin="apple"; remote_origin_ms=0; remote_origin_sha=""
    if cc_line=$("${SSH[@]}" "$MAC_CC_PROBE" 2>/dev/null); then
        read -r cc_val cc_mtime cc_now cc_busy cc_origin cc_origin_ms cc_origin_sha <<<"$cc_line"
        [[ "${cc_busy:-0}" == "1" ]] && remote_busy=1
        [[ -n "${cc_origin:-}" ]] && remote_origin="$cc_origin"
        [[ "${cc_origin_ms:-0}" =~ ^[0-9]+$ ]] && remote_origin_ms="$cc_origin_ms"
        [[ "${cc_origin_sha:-}" =~ ^[0-9a-f]{64}$ ]] && remote_origin_sha="$cc_origin_sha"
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
        if [[ -n $remote_cc && -n "$REMOTE_SKIP_KEY" && "$REMOTE_SKIP_KEY" == cc:* && "cc:$remote_cc" != "$REMOTE_SKIP_KEY" ]]; then
            REMOTE_SKIP_KEY=""
        fi
        if [[ -n $remote_cc && "cc:$remote_cc" == "$REMOTE_SKIP_KEY" ]]; then
            remote_info="empty"; mark_online; remote_ok=1; remote_same=1
        elif [[ -n $remote_cc && $remote_cc == "$REMOTE_CC_CACHE" ]] && (( REMOTE_INFO_VALID )) && [[ $last != none || "$REMOTE_INFO_CACHE" == "empty" ]]; then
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
            if [[ "$remote_info" == *furl* ]]; then
                # `clipboard info` for a furl is only "«class furl», <length>" —
                # consecutive iPhone photos (IMG_6829.png, IMG_6830.png) collide on
                # length. Fingerprint on the resolved PATH (fresh UUID per UC copy).
                furl_path=$("${SSH[@]}" "$OSA_FURL_PATH" 2>/dev/null || true)
                if [[ -z "$furl_path" ]]; then
                    remote_cache_ok=0
                    log "WARN furl detected in clipboard info but path probe returned empty — will retry"
                elif [[ "$furl_path" != "$FURL_PATH_CACHE" || "$fresh_apple" == 1 ]]; then
                    log "phone file URL detected"
                    if ferry_furl; then
                        FURL_PATH_CACHE="$furl_path"
                        REMOTE_INFO_CACHE="$remote_info"
                        remote_applied=1
                    else
                        remote_cache_ok=0
                    fi
                else
                    REMOTE_INFO_CACHE="$remote_info"
                fi
            elif [[ "$remote_info" == *PNGf* || ( "$remote_info" != *utf8* && ( "$remote_info" == *"TIFF picture"* || "$remote_info" == *"JPEG picture"* ) ) ]]; then
                FURL_PATH_CACHE=""
                # Direct image on the Mac clipboard: fetch whenever changeCount moved
                # (or, without ucwatch, whenever the clipboard-info fingerprint moved).
                if [[ -n "$remote_cc" || "$remote_info" != "$REMOTE_INFO_CACHE" ]]; then
                    part="${IMG_TMP}.part"
                    if fetch_remote_png > "$part"; then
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
                                mv -f "$part" "$IMG_TMP"
                                echo "$remote_h" > "$LAST_HASH_FILE"
                                record 'mac->linux' image "$size"
                                log "mac->linux image ${size}B ${remote_h:0:12}"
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
                            remote_cache_ok=0
                            log "WARN mac->linux image fetch returned 0B — will retry"
                        fi
                    else
                        rm -f "$part"
                        remote_cache_ok=0
                        log "WARN mac->linux image fetch failed — will retry"
                    fi
                fi
            else
                FURL_PATH_CACHE=""
                text_cmd="LC_ALL=$MAC_LOCALE pbpaste"
                if [[ "$remote_info" == native:utf8 ]]; then
                    text_cmd="\"\$HOME/bin/ucwatch\" --read $remote_cc"
                fi
                read_rc=0
                read_text "${SSH[@]}" "$text_cmd" || read_rc=$?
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
                                echo "$remote_h" > "$LAST_HASH_FILE"
                                record 'mac->linux' text "$text_bytes"
                                log "mac->linux text ${text_bytes}B ${remote_h:0:12}"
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
    if [[ "${local_types:-}" == *image/png* ]]; then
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
            if [[ "$local_h" != "$last" ]]; then
                if [[ -n "$remote_origin_sha" && "$local_h" == "$remote_origin_sha" ]]; then
                    echo "$local_h" > "$LAST_HASH_FILE"
                    sleep "$POLL_SECS"
                    continue
                fi
                rc=0
                new_cc=$(push_png_to_mac "$local_h" < "$LOCAL_IMG_TMP") || rc=$?
                if (( rc == 0 )); then
                    echo "$local_h" > "$LAST_HASH_FILE"
                    mark_online
                    record 'linux->mac' image "$size"
                    log "linux->mac image ${size}B ${local_h:0:12}"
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
            if [[ "$local_h" != "$last" ]]; then
                if [[ -n "$remote_origin_sha" && "$local_h" == "$remote_origin_sha" ]]; then
                    echo "$local_h" > "$LAST_HASH_FILE"
                    sleep "$POLL_SECS"
                    continue
                fi
                rc=0
                new_cc=$(printf %s "$local_clip" | push_text_to_mac "$local_h") || rc=$?
                if (( rc == 0 )); then
                    echo "$local_h" > "$LAST_HASH_FILE"
                    mark_online
                    record 'linux->mac' text "$text_bytes"
                    log "linux->mac text ${text_bytes}B ${local_h:0:12}"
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
