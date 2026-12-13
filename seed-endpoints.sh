#!/usr/bin/env bash
# Seed new-api with OpenAI-compatible endpoints (no auth) from a file.
#
# The file ($ENDPOINTS_FILE, default /endpoints.txt) lists one endpoint per
# line; comments (#) and blank lines are ignored. Each line becomes one
# new-api channel (type OpenAI) whose base URL is the line, with the tor
# SOCKS5 proxy attached. Model lists are discovered from <base>/v1/models
# through the channel's tor proxy.
#
# The script is idempotent: channels are matched by name (= base URL) and
# tag; channels carrying the tag that are no longer in the file are deleted.
# It provisions a global API key only when explicitly enabled
# (GLOBAL_API_KEY_ENABLED=true); by default no bearer key is created.
#
# Model lists come from new-api's built-in, proxy-aware channel fetch
# (GET /api/channel/fetch_models/:id), which queries <base>/v1/models
# through the channel's tor proxy - no separate curl-through-tor needed.
# The seed waits for tor to fully bootstrap before reconciling, retries the
# whole run up to SEED_ATTEMPTS times, and writes /data/.seed-ok on success;
# tor-guard re-runs it when that marker is missing and tor is ready.
#
# With OPEN_RELAY (default true) the seed also provisions the nginx front
# proxy's injected relay key, so /v1/* works without any bearer key on a
# trusted network.
set -uo pipefail

# supervisord hands supervised programs an open stdin pipe; without this,
# any bare `jq` (no -n, no stdin redirect) would block forever reading it.
exec 0</dev/null

API_BASE="http://127.0.0.1:${PORT:-8080}"
ENDPOINTS_FILE="${ENDPOINTS_FILE:-/endpoints.txt}"
TOR_SOCKS="${TOR_SOCKS_URL:-socks5h://127.0.0.1:${TOR_SOCKS_PORT:-9050}}"
TOR_CONTROL_PORT="${TOR_CONTROL_PORT:-9051}"
NOAUTH_KEY="${NOAUTH_KEY:-sk-no-auth}"
CHANNEL_TAG="endpoints-file"
TOKEN_NAME="global-api-key"
# Opt-in global API key: only created when explicitly enabled (true/1/yes/on).
GLOBAL_API_KEY_ENABLED="${GLOBAL_API_KEY_ENABLED:-false}"
case "$(printf '%s' "$GLOBAL_API_KEY_ENABLED" | tr '[:upper:]' '[:lower:]')" in
    true|1|yes|on) GLOBAL_API_KEY_ENABLED=true ;;
    *) GLOBAL_API_KEY_ENABLED=false ;;
esac
# Open relay (default on): the nginx front injects a container-internal
# bearer key for /v1/*, so clients on a trusted network need no key.
# Set OPEN_RELAY=false to require bearer tokens instead.
OPEN_RELAY="${OPEN_RELAY:-true}"
case "$(printf '%s' "$OPEN_RELAY" | tr '[:upper:]' '[:lower:]')" in
    false|0|no|off) OPEN_RELAY=false ;;
    *) OPEN_RELAY=true ;;
esac
NGINX_KEY_FILE="${NGINX_KEY_FILE:-/etc/nginx/lan-relay-key.conf}"
ROOT_USER="${ROOT_USER:-root}"
ROOT_PASSWORD_FILE="/data/.root-password"
API_TIMEOUT="${API_TIMEOUT:-30}"
MODEL_FETCH_TIMEOUT="${MODEL_FETCH_TIMEOUT:-60}"
# Bounded retries: a failed attempt (new-api briefly unreachable, tor not
# bootstrapped yet, transient API error, or the kill switch stopping
# new-api mid-seed) is retried; only after all attempts fail does the
# script exit non-zero. On success it writes a marker tor-guard checks to
# decide whether a re-seed is needed.
SEED_ATTEMPTS="${SEED_ATTEMPTS:-3}"
SEED_RETRY_DELAY="${SEED_RETRY_DELAY:-30}"
SEED_OK_MARKER="/data/.seed-ok"
TOR_COOKIE_FILE="${TOR_COOKIE_FILE:-/data/tor/control_auth_cookie}"

COOKIE_JAR="$(mktemp)"
trap 'rm -f "$COOKIE_JAR"' EXIT

log() { echo "[seed] $(date -u +%FT%TZ) $*"; }
die() { log "ERROR: $*"; exit 1; }

# Local admin API calls never go through tor.
api() { # api METHOD PATH [JSON-BODY] [TIMEOUT]
    local method="$1" path="$2" body="${3:-}" timeout="${4:-$API_TIMEOUT}"
    local args=(-sS --noproxy '*' -m "$timeout"
                -b "$COOKIE_JAR" -c "$COOKIE_JAR"
                -X "$method" -H 'Content-Type: application/json')
    [ -n "${ADMIN_TOKEN:-}" ] && args+=(-H "Authorization: Bearer ${ADMIN_TOKEN}")
    [ -n "$body" ] && args+=(-d "$body")
    curl "${args[@]}" "${API_BASE}${path}"
}

api_ok() { jq -e '.success == true' >/dev/null 2>&1; }

# tor control port helper (same protocol as tor-guard.sh). Authenticates
# with tor's cookie file (0600, root-readable) - no secret in the env.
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

# Everything below runs as one attempt; the retry wrapper at the bottom of
# the script calls it in a subshell so die/exit only ends the attempt.
seed_body() {
# ---------------------------------------------------------------- wait for API
for _ in $(seq 1 90); do
    curl -sS --noproxy '*' -m 5 -o /dev/null "$API_BASE/api/setup" 2>/dev/null && break
    sleep 2
done
curl -sS --noproxy '*' -m 5 -o /dev/null "$API_BASE/api/setup" 2>/dev/null \
    || die "new-api not reachable at $API_BASE after 180s"

# ------------------------------------------- wait for tor (model discovery)
phase=""
for _ in $(seq 1 90); do
    phase="$(ctrl 'GETINFO status/bootstrap-phase' 2>/dev/null || true)"
    [[ "$phase" == *"PROGRESS=100"* ]] && break
    sleep 2
done
[[ "$phase" == *"PROGRESS=100"* ]] \
    || die "tor not fully bootstrapped after 180s; model discovery requires tor (attempt will be retried)"
log "tor bootstrapped"

# ------------------------------------------------------------- root account
ROOT_PASSWORD="${ROOT_PASSWORD:-}"
setup_resp="$(api GET /api/setup)"
setup_done="$(printf '%s' "$setup_resp" | jq -r '.data.status // false' 2>/dev/null)"
if [ "$setup_done" != "true" ]; then
    if [ -z "$ROOT_PASSWORD" ] && [ -f "$ROOT_PASSWORD_FILE" ]; then
        ROOT_PASSWORD="$(cat "$ROOT_PASSWORD_FILE")"
    fi
    if [ -z "$ROOT_PASSWORD" ]; then
        ROOT_PASSWORD="$(od -vN 10 -An -tx1 /dev/urandom | tr -d ' \n')"
        (umask 077; printf '%s' "$ROOT_PASSWORD" > "$ROOT_PASSWORD_FILE") \
            || die "cannot persist root password to $ROOT_PASSWORD_FILE"
        log "=============================================================="
        log "Generated root login (user: ${ROOT_USER})"
        log "  password: ${ROOT_PASSWORD}"
        log "  (also stored in ${ROOT_PASSWORD_FILE}; rotate it in the console)"
        log "=============================================================="
    fi
    resp="$(api POST /api/setup \
        "$(jq -nc --arg u "$ROOT_USER" --arg p "$ROOT_PASSWORD" \
            '{username:$u, password:$p, confirmPassword:$p}')")"
    printf '%s' "$resp" | api_ok || die "initial setup failed: $resp"
    log "root account created (user: $ROOT_USER)"
fi

# ------------------------------------------------------------------- login
if [ -z "$ROOT_PASSWORD" ] && [ -f "$ROOT_PASSWORD_FILE" ]; then
    ROOT_PASSWORD="$(cat "$ROOT_PASSWORD_FILE")"
fi
[ -n "$ROOT_PASSWORD" ] || die "no admin password available; set ROOT_PASSWORD to match the existing admin account"
login_resp="$(api POST /api/user/login \
    "$(jq -nc --arg u "$ROOT_USER" --arg p "$ROOT_PASSWORD" '{username:$u, password:$p}')")"
printf '%s' "$login_resp" | api_ok \
    || die "login as $ROOT_USER failed (does ROOT_PASSWORD match the existing admin?): $login_resp"
log "logged in as $ROOT_USER"
ADMIN_TOKEN="$(printf '%s' "$login_resp" | jq -r '.data.access_token // empty')"
[ -n "$ADMIN_TOKEN" ] || log "WARNING: no access token in login response; admin API calls may be rejected"

# ------------------------------------------------------------- API token
# Opt-in: no bearer key is provisioned unless GLOBAL_API_KEY_ENABLED is set.
# new-api's relay always requires a valid system token (there is no open
# mode); keys can also be created/revoked in the console (Tokens page).
tokens_resp="$(api GET '/api/token/?p=1&page_size=100')"
tid="$(printf '%s' "$tokens_resp" \
    | jq -r --arg n "$TOKEN_NAME" '[.data.items[]? | select(.name == $n)][0].id // empty')"
if [ "$GLOBAL_API_KEY_ENABLED" != true ]; then
    if [ -n "$tid" ]; then
        log "global API key opt-in is OFF; existing '${TOKEN_NAME}' (id ${tid}) left untouched - revoke it in the console if unwanted"
    else
        log "global API key not created (opt-in: GLOBAL_API_KEY_ENABLED=true); create keys in the console or enable the env var"
    fi
elif [ -n "$tid" ]; then
    log "token '${TOKEN_NAME}' already exists (id ${tid})"
else
    resp="$(api POST /api/token/ \
        "$(jq -nc --arg n "$TOKEN_NAME" \
            '{name:$n, expired_time:-1, unlimited_quota:true,
              group:"default", model_limits_enabled:false, remain_quota:0}')")"
    printf '%s' "$resp" | api_ok || die "token creation failed: $resp"
    tokens_resp="$(api GET '/api/token/?p=1&page_size=100')"
    tid="$(printf '%s' "$tokens_resp" \
        | jq -r --arg n "$TOKEN_NAME" '[.data.items[]? | select(.name == $n)][0].id // empty')"
    key="$(api POST "/api/token/${tid}/key" | jq -r '.data.key // empty')"
    if [ -n "$key" ] && [ "$key" != "null" ]; then
        log "=============================================================="
        log "global API key '${TOKEN_NAME}' created. Use it as the bearer key:"
        log "  curl http://localhost:8080/v1/chat/completions -H \"Authorization: Bearer ${key}\""
        log "=============================================================="
    else
        log "token '${TOKEN_NAME}' created (id ${tid}); retrieve its key in the console or via POST /api/token/${tid}/key"
    fi
fi

# ------------------------------------------------------------ open relay key
# new-api has no open mode - its relay endpoints always require a bearer
# token - so the nginx front injects a container-internal key for /v1/*
# (OPEN_RELAY, default true): clients on a trusted network need no key.
# Provision the internal token, hand its key to nginx, and reload it. The
# key never leaves the container. OPEN_RELAY=false resets the injection so
# /v1/* requires bearer tokens again.
OPEN_RELAY_KEY_NAME="open-relay-key"

write_relay_key_map() { # write_relay_key_map KEY -> nginx map file (atomic)
    local key="$1" tmp
    tmp="$(mktemp "$(dirname "$NGINX_KEY_FILE")/.lan-relay-key.XXXXXX")" || return 1
    {
        printf 'map $http_authorization $authorization_out {\n'
        printf '    default $http_authorization;\n'
        printf '    ""      "Bearer %s";\n' "$key"
        printf '}\n'
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$NGINX_KEY_FILE"
}

if [ "$OPEN_RELAY" != false ]; then
    open_tokens="$(api GET '/api/token/?p=1&page_size=200')"
    open_tid="$(printf '%s' "$open_tokens" \
        | jq -r --arg n "$OPEN_RELAY_KEY_NAME" '[.data.items[]? | select(.name == $n)][0].id // empty')"
    if [ -z "$open_tid" ]; then
        resp="$(api POST /api/token/ \
            "$(jq -nc --arg n "$OPEN_RELAY_KEY_NAME" \
                '{name:$n, expired_time:-1, unlimited_quota:true,
                  group:"default", model_limits_enabled:false, remain_quota:0}')")"
        printf '%s' "$resp" | api_ok || die "open-relay token creation failed: $resp"
        open_tokens="$(api GET '/api/token/?p=1&page_size=200')"
        open_tid="$(printf '%s' "$open_tokens" \
            | jq -r --arg n "$OPEN_RELAY_KEY_NAME" '[.data.items[]? | select(.name == $n)][0].id // empty')"
    fi
    [ -n "$open_tid" ] || die "could not resolve the open-relay token id"
    # POST /api/token/:id/key returns the stored key; it does not rotate it.
    open_key="$(api POST "/api/token/${open_tid}/key" | jq -r '.data.key // empty')"
    [ -n "$open_key" ] || die "could not retrieve the open-relay key"
    write_relay_key_map "$open_key" || die "could not write $NGINX_KEY_FILE"
    nginx -s reload 2>/dev/null || log "WARNING: nginx reload failed; it will pick the key up on its next start"
    log "open relay enabled: /v1/* needs no bearer key (internal key injected by nginx)"
else
    write_relay_key_map "open-relay-not-configured" || die "could not reset $NGINX_KEY_FILE"
    nginx -s reload 2>/dev/null || true
    log "open relay disabled (OPEN_RELAY=false): /v1/* requires a bearer token"
fi

# ---------------------------------------------------------- endpoints file
if [ ! -f "$ENDPOINTS_FILE" ]; then
    log "no endpoints file at $ENDPOINTS_FILE - nothing to seed"
    return 0
fi

# Normalize: strip CR, whitespace, comments, and known path suffixes so that
# both "https://host" and "https://host/v1/chat/completions" work.
strip_suffix() {
    local u="$1" new
    while true; do
        new="$(printf '%s' "$u" | sed -E \
            's#/(v1/chat/completions|chat/completions|v1/responses|responses|v1/completions|completions|v1/embeddings|embeddings|v1/models|models|v1)$##')"
        new="$(printf '%s' "$new" | sed -E 's#/$##')"
        [ "$new" = "$u" ] && break
        u="$new"
    done
    printf '%s' "$u"
}

declare -A seen=()
bases=()
while IFS= read -r line || [ -n "$line" ]; do
    url="${line%%$'\r'}"
    url="$(printf '%s' "$url" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [ -z "$url" ] && continue
    case "$url" in \#*) continue ;; esac
    base="$(strip_suffix "$url")"
    case "$base" in
        http://*|https://*) ;;
        *) log "SKIP (not an http(s) URL): $url"; continue ;;
    esac
    [ -n "${seen[$base]:-}" ] && continue
    seen["$base"]=1
    bases+=("$base")
done < "$ENDPOINTS_FILE"

if [ "${#bases[@]}" -eq 0 ]; then
    log "endpoints file contains no usable entries - nothing to seed"
    return 0
fi
log "seeding ${#bases[@]} endpoint(s) from $ENDPOINTS_FILE"

# ------------------------------------------------------- existing channels
list_channels() {
    local page=1 out='[]' resp items total got
    while true; do
        resp="$(api GET "/api/channel/?p=${page}&page_size=200")"
        printf '%s' "$resp" | api_ok || { log "WARNING: channel list failed: $resp" >&2; return 1; }
        items="$(printf '%s' "$resp" | jq -c '.data.items // []')"
        out="$(jq -c -n --argjson a "$out" --argjson b "$items" '$a + $b')"
        total="$(printf '%s' "$resp" | jq -r '.data.total // 0')"
        got="$(printf '%s' "$out" | jq 'length')"
        { [ "$got" -ge "$total" ] || [ "$page" -ge 50 ]; } && break
        page=$((page + 1))
    done
    printf '%s' "$out"
}
existing="$(list_channels)" \
    || die "channel list failed; refusing to seed (proceeding with an empty list would create duplicates)"

# ------------------------------------------------------------- model fetch
# new-api's built-in channel fetch (GET /api/channel/fetch_models/:id):
# queries <base_url>/v1/models through the channel's configured proxy (the
# tor SOCKS proxy) and returns normalized ids. Returns non-zero (and no
# output) when the fetch fails or yields no models.
fetch_models() { # fetch_models CHANNEL_ID -> comma-joined ids on stdout
    local cid="$1" resp models
    resp="$(api GET "/api/channel/fetch_models/${cid}" "" "$MODEL_FETCH_TIMEOUT")" || return 1
    printf '%s' "$resp" | api_ok || return 1
    models="$(printf '%s' "$resp" | jq -r '
        [(.data // [])[] | select(type == "string" and . != "")] | join(",")' 2>/dev/null)" || return 1
    [ -n "$models" ] || return 1
    printf '%s' "$models"
}

# ------------------------------------------------------- create/update loop
setting_json="$(jq -nc --arg p "$TOR_SOCKS" '{proxy:$p}')"
failures=0
for base in "${bases[@]}"; do
    chan_json="$(jq -nc \
        --arg name "$base" --arg key "$NOAUTH_KEY" --arg base "$base" \
        --arg tag "$CHANNEL_TAG" --argjson setting "$setting_json" \
        '{type: 1, name: $name, key: $key, base_url: $base,
          group: "default", tag: $tag, setting: ($setting | tostring)}')"

    cid="$(printf '%s' "$existing" \
        | jq -r --arg n "$base" --arg t "$CHANNEL_TAG" \
            '[.[] | select(.name == $n and .tag == $t)][0].id // empty')"

    if [ -n "$cid" ]; then
        resp="$(api PUT /api/channel/ \
            "$(jq -c --argjson id "$cid" '. + {id:$id}' <<<"$chan_json")")"
        action="updated"
    else
        resp="$(api POST /api/channel/ \
            "$(jq -nc --argjson c "$chan_json" '{mode:"single", channel:$c}')")"
        action="created"
    fi

    if ! printf '%s' "$resp" | api_ok; then
        log "ERROR: failed to ${action} channel for ${base}: $resp"
        failures=$((failures + 1))
        continue
    fi
    # A created channel's id comes back in the response (data.id).
    [ "$action" = created ] && cid="$(printf '%s' "$resp" | jq -r '.data.id // empty')"

    # Discover the model list through the built-in proxy-aware fetch and
    # store it on the channel. A failed fetch is only a warning: the
    # channel stays (usable once models are added in the console) and the
    # next seed run retries. An update never wipes a previously stored list
    # (empty/absent models is skipped by new-api's patch update).
    if [ -z "$cid" ]; then
        log "${action} channel for ${base} (WARNING: no channel id; cannot discover models)"
        continue
    fi
    if models="$(fetch_models "$cid")"; then
        resp="$(api PUT /api/channel/ \
            "$(jq -nc --argjson id "$cid" --arg m "$models" '{id:$id, models:$m}')")"
        if printf '%s' "$resp" | api_ok; then
            log "${action} channel for ${base} (models: ${models})"
        else
            log "ERROR: failed to store models for ${base}: $resp"
            failures=$((failures + 1))
        fi
    else
        log "${action} channel for ${base} (WARNING: models not discovered through tor; add models in the console or fix the endpoint)"
    fi
done

# ------------------------------------------- delete stale tagged channels
while read -r cid cname; do
    [ -n "$cid" ] || continue
    keep=0
    for b in "${bases[@]}"; do
        [ "$b" = "$cname" ] && { keep=1; break; }
    done
    if [ "$keep" -eq 0 ]; then
        resp="$(api DELETE "/api/channel/${cid}")"
        if printf '%s' "$resp" | api_ok; then
            log "deleted stale channel for ${cname} (no longer in endpoints file)"
        else
            log "ERROR: failed to delete stale channel ${cname}: $resp"
            failures=$((failures + 1))
        fi
    fi
done < <(printf '%s' "$existing" \
    | jq -r --arg t "$CHANNEL_TAG" '.[] | select(.tag == $t) | "\(.id) \(.name)"')

log "seeding finished (${failures} failure(s))"
[ "$failures" -eq 0 ] || return 1
return 0
}

# ---------------------------------------------------------------------- run
# Bounded retries; on success write the marker tor-guard watches for.
attempt=1
while true; do
    if (seed_body); then
        touch "$SEED_OK_MARKER" 2>/dev/null || true
        exit 0
    fi
    if [ "$attempt" -ge "$SEED_ATTEMPTS" ]; then
        log "FATAL: seeding failed after ${SEED_ATTEMPTS} attempt(s)"
        exit 1
    fi
    log "seed attempt ${attempt} failed; retrying in ${SEED_RETRY_DELAY}s"
    sleep "$SEED_RETRY_DELAY"
    attempt=$((attempt + 1))
done