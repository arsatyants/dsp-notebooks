#!/usr/bin/env bash
# Check post-quantum readiness of this machine: OpenSSL, TLS 1.3 hybrid key exchange,
# ML-DSA certificates, OpenSSH, and the libraries that common clients link against.
#
# Usage: ./check_pqc.sh [host ...]
#   With no hosts, everything runs locally (no network).
#   With hosts, also checks whether each host negotiates X25519MLKEM768 over TLS 1.3.

set -u
PASS=0; FAIL=0; WARN=0
ok()   { printf '  \033[32m[OK]\033[0m   %s\n' "$*"; PASS=$((PASS+1)); }
bad()  { printf '  \033[31m[FAIL]\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
warn() { printf '  \033[33m[WARN]\033[0m %s\n' "$*"; WARN=$((WARN+1)); }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

TMP=$(mktemp -d); trap 'kill $SRV 2>/dev/null; rm -rf "$TMP"' EXIT; SRV=

# ------------------------------------------------------------------ OpenSSL
hdr "OpenSSL"
if ! have openssl; then
    bad "openssl not found"
else
    ver=$(openssl version | awk '{print $2}')
    major=${ver%%.*}; minor=${ver#*.}; minor=${minor%%.*}
    if [ "$major" -gt 3 ] || { [ "$major" -eq 3 ] && [ "$minor" -ge 5 ]; }; then
        ok "OpenSSL $ver (>= 3.5: ML-KEM, ML-DSA, SLH-DSA built in)"
    else
        bad "OpenSSL $ver (< 3.5: no built-in PQC; needs oqs-provider or an upgrade)"
    fi

    kems=$(openssl list -kem-algorithms 2>/dev/null)
    for a in ML-KEM-768 X25519MLKEM768; do
        grep -q "$a" <<<"$kems" && ok "KEM $a" || bad "KEM $a missing"
    done
    sigs=$(openssl list -signature-algorithms 2>/dev/null)
    for a in ML-DSA-65 SLH-DSA-SHA2-128s; do
        grep -qi "$a" <<<"$sigs" && ok "signature $a" || warn "signature $a missing"
    done

    # Which groups does the default TLS config offer first? (system-wide openssl.cnf may override)
    cnf=$(openssl version -d | sed 's/.*"\(.*\)"/\1/')/openssl.cnf
    if [ -f "$cnf" ] && grep -Eqi '^\s*Groups\s*=' "$cnf"; then
        g=$(grep -Ei '^\s*Groups\s*=' "$cnf" | head -1)
        grep -qi mlkem <<<"$g" && ok "$cnf sets $g" || bad "$cnf overrides groups without ML-KEM: $g"
    else
        ok "no Groups override in $cnf (OpenSSL default list starts with X25519MLKEM768)"
    fi
fi

# ------------------------------------------------------------------ local TLS 1.3 handshake
hdr "Local TLS 1.3 handshake: X25519MLKEM768 + ML-DSA-65 certificate"
if have openssl && openssl genpkey -algorithm ML-DSA-65 -out "$TMP/ca.key" 2>/dev/null; then
    # A small CA and a leaf, both ML-DSA-65 (rustls rejects a self-signed CA used as the server cert).
    openssl genpkey -algorithm ML-DSA-65 -out "$TMP/leaf.key"
    openssl req -x509 -new -key "$TMP/ca.key" -subj /CN=pqc-test-ca -days 1 \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign -out "$TMP/ca.pem" 2>/dev/null
    openssl req -new -key "$TMP/leaf.key" -subj /CN=localhost -out "$TMP/leaf.csr" 2>/dev/null
    printf 'basicConstraints=CA:FALSE\nsubjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n' > "$TMP/ext.cnf"
    openssl x509 -req -in "$TMP/leaf.csr" -CA "$TMP/ca.pem" -CAkey "$TMP/ca.key" -CAcreateserial \
        -days 1 -extfile "$TMP/ext.cnf" -out "$TMP/leaf.pem" 2>/dev/null
    port=$(( 20000 + RANDOM % 20000 ))
    openssl s_server -accept "127.0.0.1:$port" -cert "$TMP/leaf.pem" -key "$TMP/leaf.key" \
        -tls1_3 -groups X25519MLKEM768 -quiet >/dev/null 2>&1 & SRV=$!
    for _ in $(seq 30); do (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && break; sleep 0.1; done
    out=$(openssl s_client -connect "127.0.0.1:$port" -servername localhost -tls1_3 -groups X25519MLKEM768 \
          -CAfile "$TMP/ca.pem" </dev/null 2>&1)
    grep -q "Negotiated TLS1.3 group: X25519MLKEM768" <<<"$out" && ok "openssl: key exchange X25519MLKEM768" \
        || bad "openssl: hybrid group not negotiated"
    grep -qi "Peer signature type: mldsa65\|Peer signature type: ML-DSA-65" <<<"$out" && ok "openssl: server authenticated with ML-DSA-65" \
        || warn "openssl: ML-DSA-65 signature not seen: $(grep -i 'peer signature type' <<<"$out")"
    grep -q "Verify return code: 0" <<<"$out" && ok "openssl: ML-DSA certificate chain verified" || warn "openssl: certificate not verified"

    # rustls client (crypto/rustls_check) against the same server, if it has been built.
    RUSTLS_BIN="$(dirname "$0")/rustls_check/target/release/rustls_check"
    if [ -x "$RUSTLS_BIN" ]; then
        rout=$("$RUSTLS_BIN" localhost "$port" "$TMP/ca.pem" 2>&1); rc=$?
        g=$(awk -F': ' '/key exchange group/{print $2}' <<<"$rout")
        case $rc in
            0) ok "rustls: key exchange $g, ML-DSA-65 chain verified ($(awk -F': ' '/offers groups/{print $2}' <<<"$rout" | cut -d, -f1) offered first)" ;;
            3) bad "rustls: negotiated $g instead of X25519MLKEM768" ;;
            *) bad "rustls: $(tail -1 <<<"$rout")" ;;
        esac
    else
        warn "rustls client not built (cd $(dirname "$0")/rustls_check && cargo build --release)"
    fi
else
    bad "cannot generate an ML-DSA-65 key"
fi

# ------------------------------------------------------------------ OpenSSH
hdr "OpenSSH"
if have ssh; then
    ok "$(ssh -V 2>&1)"
    kex=$(ssh -Q kex)
    grep -qx mlkem768x25519-sha256 <<<"$kex" && ok "client supports mlkem768x25519-sha256" \
        || bad "client lacks mlkem768x25519-sha256 (needs OpenSSH >= 9.9)"
    grep -q sntrup761x25519 <<<"$kex" && ok "client supports sntrup761x25519-sha512 (older PQ hybrid)"
    # Effective client order: first entry is what ssh proposes first.
    first=$(ssh -G localhost 2>/dev/null | awk '/^kexalgorithms/{print $2}' | cut -d, -f1)
    case "$first" in
        mlkem*|sntrup*) ok "ssh client proposes $first first" ;;
        *) warn "ssh client proposes $first first (PQ hybrid not preferred; check ~/.ssh/config, /etc/ssh/ssh_config)" ;;
    esac
else
    warn "ssh not installed"
fi
if have sshd || [ -x /usr/sbin/sshd ]; then
    SSHD=$(command -v sshd || echo /usr/sbin/sshd)
    if skex=$(sudo -n "$SSHD" -T 2>/dev/null | awk '/^kexalgorithms/{print $2}') && [ -n "$skex" ]; then
        case "${skex%%,*}" in
            mlkem*|sntrup*) ok "sshd prefers ${skex%%,*}" ;;
            *) warn "sshd prefers ${skex%%,*}" ;;
        esac
        grep -q mlkem768x25519 <<<"$skex" || bad "sshd does not offer mlkem768x25519-sha256"
    else
        # Without root, ask the running server what it offers.
        if have ssh && (exec 3<>/dev/tcp/127.0.0.1/22) 2>/dev/null; then
            srv=$(ssh -vv -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no \
                  -o UserKnownHostsFile=/dev/null 127.0.0.1 true 2>&1 | awk '/kex: algorithm:/{print $NF; exit}')
            case "$srv" in
                mlkem*|sntrup*) ok "local sshd negotiated $srv" ;;
                "") warn "could not read the negotiated kex from local sshd" ;;
                *) bad "local sshd negotiated $srv (not post-quantum)" ;;
            esac
        else
            warn "sshd installed but not listening on 127.0.0.1:22"
        fi
    fi
fi

# ------------------------------------------------------------------ libraries used by clients
hdr "Client libraries"
if have python3; then
    pv=$(python3 -c 'import ssl; print(ssl.OPENSSL_VERSION)')
    grep -Eq 'OpenSSL 3\.([5-9]|[1-9][0-9])' <<<"$pv" && ok "python3 ssl: $pv" || warn "python3 ssl: $pv"
fi
if have curl; then
    cv=$(curl --version | head -1)
    grep -Eq 'OpenSSL/3\.([5-9]|[1-9][0-9])' <<<"$cv" && ok "curl: $(grep -o 'OpenSSL/[0-9.]*' <<<"$cv")" \
        || warn "curl TLS backend: $(awk '{print $5}' <<<"$cv") (check it supports X25519MLKEM768)"
fi
if have go; then
    gv=$(go env GOVERSION)
    case "$gv" in go1.2[4-9]*|go1.[3-9]*) ok "Go $gv (crypto/tls enables X25519MLKEM768 by default)" ;;
                  *) warn "Go $gv (< 1.24: no ML-KEM in crypto/tls)" ;; esac
fi
if have rustc; then
    ok "$(rustc --version) (the toolchain has no TLS; PQ support depends on the crates below)"
    # Scan Cargo.lock files under RUST_DIR (default: $HOME/code) for TLS crates.
    RUST_DIR=${RUST_DIR:-$HOME/code}
    locks=$(find "$RUST_DIR" -name Cargo.lock -not -path '*/target/*' 2>/dev/null)
    [ -z "$locks" ] && warn "no Cargo.lock under $RUST_DIR (set RUST_DIR=/path/to/projects)"
    tls_free=0
    for lock in $locks; do
        proj=$(dirname "$lock")
        ver() { awk -v n="$1" '$0=="name = \""n"\""{getline; gsub(/"/,"",$3); print $3}' "$lock" | sort -V | tail -1; }
        r=$(ver rustls); o=$(ver openssl-sys); n=$(ver native-tls)
        if [ -n "$r" ]; then
            # rustls with the aws-lc-rs provider:
            #   < 0.23.22        no X25519MLKEM768
            #   0.23.22–0.23.26  X25519MLKEM768 supported but offered last (opt-in feature prefer-post-quantum)
            #   >= 0.23.27       prefer-post-quantum is a default feature: X25519MLKEM768 offered first
            # The ring provider has no ML-KEM at all.
            ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$2" ]; }
            if [ -z "$(ver aws-lc-rs)" ]; then
                warn "$proj: rustls $r without aws-lc-rs (ring provider has no ML-KEM)"
            elif ge "$r" 0.23.27; then
                ok "$proj: rustls $r + aws-lc-rs (X25519MLKEM768 offered first by default)"
            elif ge "$r" 0.23.22; then
                warn "$proj: rustls $r offers X25519MLKEM768 last; enable feature prefer-post-quantum or upgrade to >= 0.23.27"
            else
                bad "$proj: rustls $r (< 0.23.22: no X25519MLKEM768; upgrade)"
            fi
        fi
        [ -n "$o" ] && ok "$proj: openssl-sys $o (uses system OpenSSL $(openssl version | awk '{print $2}') unless vendored)"
        [ -n "$n" ] && [ -z "$o" ] && warn "$proj: native-tls $n (backend depends on platform)"
        [ -z "$r$o$n" ] && tls_free=$((tls_free+1))
    done
    [ "${tls_free:-0}" -gt 0 ] && ok "$tls_free Rust project(s) under $RUST_DIR use no TLS crates"
fi
if have java; then
    warn "Java found: $(java -version 2>&1 | head -1); JDK TLS gets ML-KEM hybrids only in recent releases"
fi

# ------------------------------------------------------------------ remote hosts (optional)
if [ $# -gt 0 ]; then
    hdr "Remote hosts (TLS 1.3, X25519MLKEM768)"
    for h in "$@"; do
        out=$(timeout 10 openssl s_client -connect "$h:443" -servername "$h" -tls1_3 \
              -groups X25519MLKEM768:X25519 </dev/null 2>&1)
        g=$(grep -o 'Negotiated TLS1.3 group: .*' <<<"$out" | cut -d' ' -f4)
        case "$g" in
            X25519MLKEM768) ok "$h: $g" ;;
            "") bad "$h: no TLS 1.3 handshake" ;;
            *) warn "$h: $g (server has no PQ hybrid)" ;;
        esac
    done
fi

hdr "Summary: $PASS ok, $WARN warnings, $FAIL failures"
[ "$FAIL" -eq 0 ]
