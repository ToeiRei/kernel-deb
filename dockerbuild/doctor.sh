#!/usr/bin/env bash
# Checks whether this machine is ready to build kernel-deb ('make doctor').
set -uo pipefail
cd "$(dirname "$0")" || exit 1

problems=0
if [[ -t 1 ]]; then G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' N=$'\033[0m'; else G='' Y='' R='' N=''; fi
ok()   { printf '  %sok%s    %s\n' "$G" "$N" "$*"; }
warn() { printf '  %swarn%s  %s\n' "$Y" "$N" "$*"; }
bad()  { printf '  %sFAIL%s  %s\n' "$R" "$N" "$*"; problems=$((problems + 1)); }

echo "Tools"
for t in docker make tar; do
    command -v "$t" >/dev/null && ok "$t" || bad "$t is missing"
done
docker compose version >/dev/null 2>&1 && ok "docker compose" || bad "docker compose plugin is missing"
docker info >/dev/null 2>&1 && ok "docker daemon reachable" || bad "cannot talk to the docker daemon"
for t in sqlite3 uuidgen; do
    command -v "$t" >/dev/null && ok "$t (buildtime)" || warn "$t missing: build times will not be recorded"
done

echo "Secrets"
if [[ -f config.json ]] && command -v jq >/dev/null; then
    jq empty config.json 2>/dev/null || bad "config.json is not valid JSON"
    for k in maintainer packagecloud_deb gh_token; do
        [[ -n "$(jq -r --arg k "$k" '.[$k] // empty' config.json)" ]] && ok "config.json: $k set" || bad "config.json: $k is empty"
    done
    [[ "$(jq -r '.ccopts // empty' config.json)" == *ccache* ]] && ok "config.json: ccopts uses ccache" || warn "config.json: ccopts does not use ccache"
elif [[ -f config.json ]]; then
    warn "jq missing on the host; config.json not checked"
else
    bad "config.json missing (copy config.json.sample)"
fi
[[ -s .packagecloud ]] && ok ".packagecloud present" || warn ".packagecloud is empty: 'make upload' will fail"

echo "Signing key"
if [[ -f keys/signing_key.pem && -f keys/signing_cert.pem ]]; then
    ok "keys/ present"
    if command -v openssl >/dev/null; then
        fp=$(openssl x509 -in keys/signing_cert.pem -noout -fingerprint -sha256 | cut -d= -f2)
        ok "fingerprint: $fp   (must be the same on every machine)"
        if [[ -f ../certs/kernel-deb-signing.der ]]; then
            if cmp -s <(openssl x509 -in keys/signing_cert.pem -outform DER) ../certs/kernel-deb-signing.der; then
                ok "certs/kernel-deb-signing.der matches the key"
            else
                bad "certs/kernel-deb-signing.der does NOT match keys/signing_cert.pem"
            fi
        else
            warn "certs/kernel-deb-signing.der missing (it is created by 'make keygen')"
        fi
        end=$(openssl x509 -in keys/signing_cert.pem -noout -enddate | cut -d= -f2)
        ok "certificate valid until $end"
    fi
else
    bad "no signing key: run 'make keygen' once, or copy keys/ from another machine (make bundle)"
fi

echo "Image"
if docker image inspect kernel-deb-builder:latest >/dev/null 2>&1; then
    ok "kernel-deb-builder image exists"
    v=$(docker run --rm --entrypoint ccache kernel-deb-builder:latest --version 2>/dev/null | head -n1)
    want=$(sed -n 's/^ARG CCACHE_VERSION=//p' Dockerfile)
    [[ "$v" == "ccache version $want" ]] && ok "$v (upstream build)" || bad "image ccache is '$v', expected $want"
    c=$(docker run --rm --entrypoint bash kernel-deb-builder:latest -c 'clang-$LLVM_VERSION --version | head -n1' 2>/dev/null)
    [[ -n "$c" ]] && ok "$c" || bad "clang missing in the image"
else
    warn "image not built yet: the first 'make' builds it"
fi

echo "Disk"
avail=$(df -Pk . | awk 'NR==2 {print int($4 / 1024 / 1024)}')
(( avail >= 40 )) && ok "${avail} GB free" || warn "only ${avail} GB free; a build needs about 40 GB"
ccache_size=$(du -sh "${CCACHE_HOST_DIR:-./ccache}" 2>/dev/null | cut -f1)
ok "ccache: ${ccache_size:-empty}"

echo
if (( problems > 0 )); then
    echo "$problems problem(s) found."
    exit 1
fi
echo "Ready to build."
