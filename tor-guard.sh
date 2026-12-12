#!/usr/bin/env bash
# tor guard: kill switch + periodic circuit rotation.
#
# Kill switch:  while tor is not fully bootstrapped (or its control port is
#               unreachable), new-api is stopped, so no request can leave the
#               container through any other path. It is started again as soon
#               as tor reports 100% bootstrap.
# Rotation:     every ROTATE_INTERVAL seconds tor receives a NEWNYM signal,
#               forcing all new streams onto fresh circuits.
#
# Enforcement begins only after tor's first successful bootstrap, so a cold
# start does not flap new-api up and down while tor is still connecting.
set -u

TOR_CONTROL_PORT="${TOR_CONTROL_PORT:-9051}"
ROTATE_INTERVAL="${ROTATE_INTERVAL:-3600}"
GUARD_INTERVAL="${GUARD_INTERVAL:-10}"
PASS="${TOR_CONTROL_PASSWORD:-}"

log() { echo "[tor-guard] $(date -u +%FT%TZ) $*"; }

# ctrl <control-command>: authenticate and run one control command.
# Prints tor's reply line; non-zero exit if the control port or auth fails.
ctrl() {
    local cmd="$1" reply rc
    exec 3<>"/dev/tcp/127.0.0.1/${TOR_CONTROL_PORT}" 2>/dev/null || return 1
    printf 'AUTHENTICATE "%s"\r\n' "$PASS" >&3 || { exec 3>&- 3<&-; return 1; }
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
                    else
                        log "NEWNYM rejected; tor will be re-checked next cycle"
                    fi
                    last_rotate="$now"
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