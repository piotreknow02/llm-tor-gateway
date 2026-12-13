#!/usr/bin/env bash
# tor guard: kill switch + periodic circuit rotation.
#
# Kill switch:  while tor is not fully bootstrapped (or its control port is
#               unreachable), new-api is stopped, so no request can leave the
#               container through any other path. It is started again as soon
#               as tor reports 100% bootstrap.
# Rotation:     every ROTATE_INTERVAL seconds tor receives a NEWNYM signal,
#               forcing all new streams onto fresh circuits.
# Re-seed:      if the one-shot seed program exited without success (its
#               marker file is missing) and tor is bootstrapped, the guard
#               re-runs it, at most every SEED_RETRY_COOLDOWN seconds.
#
# Enforcement begins only after tor's first successful bootstrap, so a cold
# start does not flap new-api up and down while tor is still connecting.
set -u

TOR_CONTROL_PORT="${TOR_CONTROL_PORT:-9051}"
ROTATE_INTERVAL="${ROTATE_INTERVAL:-3600}"
GUARD_INTERVAL="${GUARD_INTERVAL:-10}"
TOR_COOKIE_FILE="${TOR_COOKIE_FILE:-/data/tor/control_auth_cookie}"
SEED_OK_MARKER="${SEED_OK_MARKER:-/data/.seed-ok}"
SEED_RETRY_COOLDOWN="${SEED_RETRY_COOLDOWN:-300}"

log() { echo "[tor-guard] $(date -u +%FT%TZ) $*"; }

# ctrl <control-command>: authenticate and run one control command.
# Prints tor's reply line; non-zero exit if the control port or auth fails.
# Auth uses tor's cookie file (0600, root-readable) - no secret in the env.
ctrl() {
    local cmd="$1" reply rc cookie
    # tor expects the cookie as a 64-char hex string, unquoted: a quoted
    # argument keeps its quote characters and fails tor's length check.
    cookie="$(od -vN 32 -An -tx1 "$TOR_COOKIE_FILE" 2>/dev/null | tr -d ' \n')"
    [ -n "$cookie" ] || return 1
    exec 3<>"/dev/tcp/127.0.0.1/${TOR_CONTROL_PORT}" 2>/dev/null || return 1
    printf 'AUTHENTICATE %s\r\n' "$cookie" >&3 || { exec 3>&- 3<&-; return 1; }
    IFS= read -r -t 5 reply <&3 || { exec 3>&- 3<&-; return 1; }
    case "$reply" in 250*) ;; *) exec 3>&- 3<&-; return 1 ;; esac
    printf '%s\r\n' "$cmd" >&3 || { exec 3>&- 3<&-; return 1; }
    IFS= read -r -t 5 reply <&3
    rc=$?
    exec 3>&- 3<&-
    [ "$rc" -eq 0 ] || return 1
    printf '%s\n' "$reply"
}

# app_state: supervisor state of new-api, or empty when supervisord is
# not reachable yet (guard started before the socket existed).
app_state() {
    supervisorctl status new-api 2>/dev/null | awk '{print $2}'
}

log "guard started (rotate every ${ROTATE_INTERVAL}s, poll every ${GUARD_INTERVAL}s)"

enforce=0
last_rotate=0
last_pct=""
last_seed_try=0

while true; do
    phase="$(ctrl 'GETINFO status/bootstrap-phase' 2>/dev/null || true)"
    bootstrapped=0
    [[ "$phase" == *"PROGRESS=100"* ]] && bootstrapped=1
    # Mirror bootstrap progress into the container log (tor itself logs to
    # /var/log/tor/notices.log after the privilege drop).
    pct="${phase##*PROGRESS=}"; pct="${pct%% *}"
    if [ -n "$pct" ] && [ "$pct" != "$last_pct" ]; then
        log "tor bootstrap: ${pct}%"
        last_pct="$pct"
    fi

    if [ "$bootstrapped" -eq 1 ]; then
        if [ "$enforce" -eq 0 ]; then
            log "tor bootstrapped for the first time; kill switch armed"
            enforce=1
            last_rotate="$(date +%s)"
        fi
        state="$(app_state)"
        case "$state" in
            RUNNING|STARTING)
                now="$(date +%s)"
                if [ $(( now - last_rotate )) -ge "$ROTATE_INTERVAL" ]; then
                    if reply="$(ctrl 'SIGNAL NEWNYM')" && [[ "$reply" == 250* ]]; then
                        log "circuit rotated (NEWNYM accepted)"
                        last_rotate="$now"
                    else
                        log "NEWNYM rejected; retrying next cycle"
                    fi
                fi
                ;;
            STOPPED|BACKOFF|FATAL|EXITED)
                log "tor healthy; releasing kill switch (starting new-api)"
                supervisorctl start new-api || true
                ;;
            *)
                # supervisord socket not up yet - nothing to do this cycle.
                ;;
        esac

        # Self-heal: re-run the one-shot seed if it exited without success
        # (tor was still cold while it ran, or the kill switch stopped
        # new-api mid-seed) and tor is ready now. The marker file written by
        # a successful seed stops the loop; the cooldown keeps a failing
        # seed from being restarted every cycle.
        if [ ! -f "$SEED_OK_MARKER" ] \
           && [ "$(supervisorctl status seed-endpoints 2>/dev/null | awk '{print $2}')" = "EXITED" ] \
           && [ $(( $(date +%s) - last_seed_try )) -ge "$SEED_RETRY_COOLDOWN" ]; then
            last_seed_try="$(date +%s)"
            log "seed exited without success; re-running it (tor is bootstrapped)"
            supervisorctl start seed-endpoints || true
        fi
    else
        if [ "$enforce" -eq 1 ]; then
            state="$(app_state)"
            case "$state" in
                RUNNING|STARTING)
                    log "KILL SWITCH: tor not bootstrapped (${phase:-control port unreachable}); stopping new-api until it reconnects"
                    supervisorctl stop new-api || true
                    ;;
            esac
        fi
    fi

    sleep "$GUARD_INTERVAL"
done