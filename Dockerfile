# Tor-routed LLM proxy.
#
# new-api (AI gateway) + tor (SOCKS5), both supervised by supervisord.
# Every outbound request leaves the container through tor; a guard process
# stops new-api whenever tor is not fully bootstrapped (kill switch) and
# rotates tor circuits with NEWNYM on an interval.
#
# Upstream endpoints (OpenAI-compatible, no auth) are seeded from a file:
#   docker run -v ./endpoints.txt:/endpoints.txt:ro -p 8080:8080 ...

FROM calciumion/new-api:v1.0.0-rc.52

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        tor \
        supervisor \
        curl \
        jq \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /var/log/supervisor /etc/tor /var/lib/tor

COPY supervisord.conf /etc/supervisor/supervisord.conf
COPY docker-entrypoint.sh seed-endpoints.sh tor-guard.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh \
             /usr/local/bin/seed-endpoints.sh \
             /usr/local/bin/tor-guard.sh

# Force all outbound traffic through the local tor SOCKS5 proxy.
# new-api's relay transport honors HTTP(S)_PROXY (socks5h = remote DNS), and
# seeded channels additionally carry the same proxy in their channel settings.
# NO_PROXY keeps local API calls (seeding, health checks) direct.
ENV PORT=8080 \
    HTTP_PROXY=socks5h://127.0.0.1:9050 \
    HTTPS_PROXY=socks5h://127.0.0.1:9050 \
    NO_PROXY=localhost,127.0.0.1 \
    ENDPOINTS_FILE=/endpoints.txt \
    TOR_SOCKS_PORT=9050 \
    TOR_CONTROL_PORT=9051 \
    ROTATE_INTERVAL=3600 \
    GUARD_INTERVAL=10 \
    NOAUTH_KEY=sk-no-auth

EXPOSE 8080
VOLUME ["/data"]

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]