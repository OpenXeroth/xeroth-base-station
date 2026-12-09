#!/usr/bin/env bats
# =============================================================================
# gnss_update_agent.sh on a network-key station (UPLOAD_KEY=), run for real
# against a local HTTP server that behaves like base.xeroth.ai/v1/releases:
# the channel pointer and release files for the right key, 401 otherwise.
# The agent stops before installing (no apply_update.sh in the test tree),
# so these tests cover polling, download, checksum and extraction.
# =============================================================================

setup() {
    AGENT="${BATS_TEST_DIRNAME}/../../payload/scripts/gnss_update_agent.sh"
    TMP="$(mktemp -d)"
    export GNSS_BASE_DIR="${TMP}/base"
    export GNSS_LOCK_FILE="${TMP}/lock"
    mkdir -p "${GNSS_BASE_DIR}/scripts" "${GNSS_BASE_DIR}/state" "${TMP}/srv/build/base_station"
    echo "1.2.8" > "${GNSS_BASE_DIR}/state/version"

    # A release 9.9.9 as release.yml publishes it.
    echo "9.9.9" > "${TMP}/srv/build/base_station/VERSION"
    printf '#!/bin/bash\n' > "${TMP}/srv/build/base_station/install.sh"
    tar -czf "${TMP}/srv/base_station-v9.9.9.tar.gz" -C "${TMP}/srv/build" base_station
    sha256sum "${TMP}/srv/base_station-v9.9.9.tar.gz" | awk '{print $1}' \
        > "${TMP}/srv/base_station-v9.9.9.tar.gz.sha256"
    echo "9.9.9" > "${TMP}/srv/stable"

    PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
    python3 - "${PORT}" "${TMP}/srv" <<'PY' &
import http.server, sys, pathlib
port, srv = int(sys.argv[1]), pathlib.Path(sys.argv[2])
routes = {
    "/v1/releases/channels/stable": srv / "stable",
    "/v1/releases/v9.9.9/base_station-v9.9.9.tar.gz": srv / "base_station-v9.9.9.tar.gz",
    "/v1/releases/v9.9.9/base_station-v9.9.9.tar.gz.sha256": srv / "base_station-v9.9.9.tar.gz.sha256",
}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("Authorization") != "Bearer xrx_goodid_goodsecret":
            self.send_response(401); self.end_headers(); return
        path = routes.get(self.path)
        if path is None:
            self.send_response(404); self.end_headers(); return
        body = path.read_bytes()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
    SERVER_PID=$!
    for _ in $(seq 50); do (echo > /dev/tcp/127.0.0.1/${PORT}) 2>/dev/null && break; sleep 0.1; done
}

teardown() {
    kill "${SERVER_PID}" 2>/dev/null || true
    rm -rf "${TMP}"
}

conf() {
    printf 'STATION_ID=XER7\nUPLOAD_KEY=%s\nUPLOAD_URL=http://127.0.0.1:%s\n' \
        "$1" "${PORT}" > "${GNSS_BASE_DIR}/scripts/station.conf"
}

result() { tr -d '[:space:]' < "${GNSS_BASE_DIR}/state/last_update_result"; }

@test "with the right key the agent reads the channel, downloads, verifies and extracts the release" {
    conf xrx_goodid_goodsecret
    run "${AGENT}"
    [ "$(tr -d '[:space:]' < "${GNSS_BASE_DIR}/state/target_version")" = "9.9.9" ]
    grep -q "DOWNLOAD_OK: base_station-v9.9.9.tar.gz (sha256 verified)" "${GNSS_BASE_DIR}/state/updates.log"
    [ -f "${GNSS_BASE_DIR}/staging/9.9.9/base_station/install.sh" ]
    # Stops at the install step only because the test tree has no apply_update.sh.
    [ "$(result)" = "apply_update_missing" ]
}

@test "a refused key is a failed poll and nothing is downloaded" {
    conf xrx_badid_badsecret
    run "${AGENT}"
    [ "$(result)" = "poll_failed" ]
    grep -q "POLL_FAILED: could not read channel stable from http://127.0.0.1:${PORT}/v1/releases" \
        "${GNSS_BASE_DIR}/state/updates.log"
    [ ! -d "${GNSS_BASE_DIR}/staging/9.9.9" ]
}

@test "when the channel names the installed version the agent does nothing" {
    conf xrx_goodid_goodsecret
    echo "9.9.9" > "${GNSS_BASE_DIR}/state/version"
    run "${AGENT}"
    [ "$(result)" = "up_to_date" ]
    [ ! -d "${GNSS_BASE_DIR}/staging/9.9.9" ]
}

@test "a release whose checksum does not match is refused" {
    conf xrx_goodid_goodsecret
    echo "0000" > "${TMP}/srv/base_station-v9.9.9.tar.gz.sha256"
    run "${AGENT}"
    [ "$(result)" = "sha256_mismatch" ]
    [ ! -d "${GNSS_BASE_DIR}/staging/9.9.9" ]
}

@test "the key is never on curl's command line" {
    ! grep -nE 'CURL_EXEC.*UPLOAD_KEY|curl .*Bearer \$' "${AGENT}"
    grep -q -- '-K -' "${AGENT}"
}
