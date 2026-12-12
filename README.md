# tor-llm-proxy

An LLM proxy image: [new-api](https://github.com/QuantumNous/new-api) gateway +
[tor](https://www.torproject.org/) in one container, supervised by supervisord.

- **All outbound requests go through tor.** new-api's relay transport honors
  `HTTP(S)_PROXY` (set to `socks5h://127.0.0.1:9050`, DNS resolved at the
  exit), and every seeded channel additionally carries the same SOCKS proxy in
  its channel settings. Nothing connects directly.
- **Endpoints file.** Mount a file with OpenAI-compatible, no-auth endpoints
  (one per line). On every start each line becomes a channel; models are
  auto-discovered from `<endpoint>/v1/models` through tor; removed lines have
  their channels deleted.
- **Kill switch.** A guard process stops `new-api` whenever tor is not fully
  bootstrapped (or its control port is unreachable) and restarts it once tor
  reconnects — requests cannot leave the container while tor is down.
- **Circuit rotation.** tor receives a `NEWNYM` signal every hour
  (`ROTATE_INTERVAL`), forcing fresh circuits for new streams.

## Build

```bash
docker build -t tor-llm-proxy .
```

## Run

```bash
docker run -d --name tor-llm-proxy \
  -p 8080:8080 \
  -v "$(pwd)/data:/data" \
  -v "$(pwd)/endpoints.txt:/endpoints.txt:ro" \
  tor-llm-proxy
```

- Console & API: <http://localhost:8080> (complete the setup wizard, or let
  the container auto-create the root account — see below).
- Persist `/data` (SQLite database + generated credentials).

### Endpoints file

`endpoints.txt`, one endpoint per line (comments with `#` allowed):

```
https://text.pollinations.ai
http://192.168.1.50:8000/v1
```

Base URLs with or without a `/v1...` suffix both work. Endpoints must not
require authentication; channels are created with the placeholder key
`sk-no-auth` (env `NOAUTH_KEY`), which no-auth servers ignore.

### First start

The seed script:

1. waits for new-api and tor,
2. creates the root account — using `ROOT_USER`/`ROOT_PASSWORD` if provided,
   otherwise generating a password, printing it once to `docker logs` and
   storing it in `/data/.root-password`,
3. creates/updates one channel per endpoint line (tag `endpoints-file`),
4. provisions a global API key **only if** `GLOBAL_API_KEY_ENABLED=true`
   (name `global-api-key`, unlimited, no expiry); the generated key is
   printed **once** to the logs. By default no key is created.

new-api's relay always requires a valid bearer token — there is no open
mode — so create keys in the console (Tokens page) or enable the env var,
then call:

```bash
curl http://localhost:8080/v1/chat/completions \
  -H "Authorization: Bearer <token-key>" \
  -H "Content-Type: application/json" \
  -d '{"model":"<model-from-/v1/models>","messages":[{"role":"user","content":"hi"}]}'
```

> **Note:** new-api gates relay requests on model pricing. If a request fails
> with `model price not configured`, enable self-use mode in the console
> (Settings → Operation settings) or configure pricing for the model. Models
> are auto-discovered only when the endpoint serves valid JSON at
> `/v1/models`; otherwise add them to the channel in the console.

Re-running the container re-reads the endpoints file (idempotent reconcile).
If the admin password was changed manually, pass the new one via
`ROOT_PASSWORD` so seeding can log in.

## Environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `PORT` | `8080` | new-api listen port |
| `ENDPOINTS_FILE` | `/endpoints.txt` | endpoints file path |
| `TOR_SOCKS_PORT` | `9050` | tor SOCKS port (container-local) |
| `GLOBAL_API_KEY_ENABLED` | `false` | provision a global API key (`global-api-key`, unlimited) and print it once; default creates no key |
| `TOR_CONTROL_PORT` | `9051` | tor control port (container-local) |
| `ROTATE_INTERVAL` | `3600` | seconds between NEWNYM circuit rotations |
| `GUARD_INTERVAL` | `10` | kill-switch polling seconds |
| `NOAUTH_KEY` | `sk-no-auth` | placeholder key sent to no-auth endpoints |
| `ROOT_USER` | `root` | admin username for auto-setup/seed login |
| `ROOT_PASSWORD` | *(generated)* | admin password; persisted to `/data/.root-password` when generated |
| `HTTP_PROXY` / `HTTPS_PROXY` | `socks5h://127.0.0.1:9050` | global outbound proxy for new-api |
| `NO_PROXY` | `localhost,127.0.0.1` | keeps local API calls direct |

## Operations

```bash
# process overview
docker exec tor-llm-proxy supervisorctl status

# tor logs / guard log (kill switch + rotations)
docker logs tor-llm-proxy

# manual circuit rotation (reads the runtime-generated control password
# from PID 1's environment; docker exec alone cannot see it)
docker exec tor-llm-proxy bash -c '
  PASS=$(tr "\0" "\n" < /proc/1/environ | sed -n "s/^TOR_CONTROL_PASSWORD=//p")
  exec 3<>/dev/tcp/127.0.0.1/9051
  printf "AUTHENTICATE \"%s\"\r\nSIGNAL NEWNYM\r\n" "$PASS" >&3
  IFS= read -r _ <&3; IFS= read -r reply <&3; echo "$reply"'

# re-seed without restarting
docker exec tor-llm-proxy /usr/local/bin/seed-endpoints.sh
```

## Security notes

- The tor SOCKS/control ports bind to `127.0.0.1` inside the container only;
  `SocksPolicy` rejects non-local clients. Only port 8080 is exposed.
- The generated root password appears once in `docker logs`; the global API
  key only exists (and is printed) when `GLOBAL_API_KEY_ENABLED=true`.
  Anyone who can read container logs can access the proxy — rotate the
  password/key after first start if the logs are shared.
- Tor exit traffic is public and often rate-limited/blocked by providers;
  expect some endpoints to reject tor exits.
- This image is for lawful use of endpoints you are authorized to access.