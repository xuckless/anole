#!/usr/bin/env bash
# anole.s3's live tests (`zig build test-s3 -Ds3-test-url=...`) against a
# throwaway MinIO in Docker: over plain HTTP, then over TLS with a CA made for
# the run. MinIO stopped publishing community images in 2025, so Chainguard's
# build of the same server is pulled by digest.
#
#   tests/s3/run.sh                                  # ports 59000/59001
#   S3_PORT=59100 ZIG=zig tests/s3/run.sh
#   tests/s3/run.sh -Doptimize=ReleaseSafe           # extra zig build arguments
#
# ANOLE_KEEP_CONTAINERS=1 leaves the containers when the script ends (CI
# collects their logs and states after a failure, then removes them).
set -euo pipefail

cd "$(dirname "$0")/../.."
. tests/lib/wait.sh
ZIG=${ZIG:-zig}
IMAGE=${S3_IMAGE:-cgr.dev/chainguard/minio@sha256:d88920d6a50bd0b088223b688be3b76c63e6205dbe494437f67ba1240ea12880}
PORT=${S3_PORT:-59000}
NAME=anole-s3-test-$$
export ANOLE_S3_TEST_KEY=anole ANOLE_S3_TEST_SECRET=anole-secret-1 ANOLE_S3_TEST_BUCKET=anole-test

CERTS=$(mktemp -d)
# mktemp makes it 0700: MinIO runs unprivileged in its container, and without
# access finds no certificate and serves plain HTTP.
chmod 755 "$CERTS"
cleanup() {
  [ -n "${ANOLE_KEEP_CONTAINERS:-}" ] || docker rm -f "$NAME-plain" "$NAME-tls" >/dev/null 2>&1 || true
  rm -rf "$CERTS"
}
trap cleanup EXIT

# A CA and a server certificate for localhost and 127.0.0.1, valid a day.
(
  cd "$CERTS"
  ec=(-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes)
  openssl req -x509 "${ec[@]}" -days 1 -subj '/CN=anole test CA' -keyout ca.key -out ca.crt \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' 2>/dev/null
  openssl req "${ec[@]}" -subj '/CN=localhost' -keyout private.key -out server.csr 2>/dev/null
  printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\n' >san.ext
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 1 \
    -extfile san.ext -out public.crt 2>/dev/null
  chmod 644 private.key public.crt ca.crt
)

round() { # plain|tls url certs-dir-or-empty [zig build arguments]
  local name=$NAME-$1 url=$2 certs=$3
  shift 3
  local run=(-d --name "$name" -p "127.0.0.1:${url##*:}:9000"
    -e MINIO_ROOT_USER="$ANOLE_S3_TEST_KEY" -e MINIO_ROOT_PASSWORD="$ANOLE_S3_TEST_SECRET")
  local server=(server /data --address :9000)
  local s3=(curl -fs -o /dev/null --user "$ANOLE_S3_TEST_KEY:$ANOLE_S3_TEST_SECRET" --aws-sigv4 aws:amz:us-east-1:s3)
  if [ -n "$certs" ]; then
    run+=(-v "$certs:/certs:ro")
    server+=(--certs-dir /certs)
    s3+=(--cacert "$certs/ca.crt")
    export ANOLE_S3_TEST_CA=$certs/ca.crt
  fi
  docker run "${run[@]}" "$IMAGE" "${server[@]}" >/dev/null
  # A signed list of the buckets needs storage and IAM both;
  # /minio/health/live answers 200 before either is initialised.
  if ! wait_until 60 "MinIO at $url to list its buckets" "${s3[@]}" "$url/"; then
    echo "MinIO did not come up at $url" >&2
    docker logs "$name" 2>&1 | tail -5 >&2 || true
    return 1
  fi
  "${s3[@]}" -S -X PUT "$url/$ANOLE_S3_TEST_BUCKET"
  "$ZIG" build test-s3 "-Ds3-test-url=$url" "$@"
}

echo "== MinIO over plain HTTP"
round plain "http://127.0.0.1:$PORT" "" "$@"
echo "== MinIO over TLS"
round tls "https://localhost:$((PORT + 1))" "$CERTS" "$@"
