#!/usr/bin/env bash
# Run the Atto programs of this repository on a built atto-source.java checkout.
#
#   ci/atto-server.sh <atto-source.java checkout, after `mvn test-compile`>
#
# Starts src/server.atto and runs all checks of rust/src/bin/resp_conformance.rs
# against it, three times, then runs five small guests and compares what they say.
# Exit status: 0 all right, 1 a check failed, 2 the run did not happen.
set -euo pipefail
stop() { echo "atto-server.sh: $*" >&2; exit 2; }
[ $# = 1 ] || stop "usage: ci/atto-server.sh <atto-source.java checkout>"
compiler=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
[ -d "$compiler/target/classes" ] || stop "$compiler is not built"
work=$(mktemp -d)
server=
finish() { [ -z "$server" ] || kill "$server" 2>/dev/null || true; rm -rf "$work"; }
trap finish EXIT

(cd "$compiler" && mvn -B -q -ntp dependency:build-classpath -Dmdep.outputFile="$work/classpath") || stop "no class path"
atto() {
  exec java -Dores.thread.native.path="$compiler/target/native/liboresthread.so" \
    --enable-native-access=ALL-UNNAMED -cp "$compiler/target/classes:$(cat "$work/classpath")" \
    dev.oreslang.launcher.OresMain --allow=NETWORK,ACTOR_SPAWN "$@"
}
cargo build -q --release --offline --manifest-path rust/Cargo.toml --bin resp_conformance || stop "no checks"

for round in 1 2 3; do
  (atto src/server.atto) > "$work/server" 2>&1 &
  server=$!
  for _ in $(seq 1 120); do
    grep -q 'listening on' "$work/server" && break
    kill -0 "$server" 2>/dev/null || break
    sleep 0.5
  done
  if ! timeout 120 rust/target/release/resp_conformance 127.0.0.1:6380 > "$work/checks" 2>&1; then
    echo "FAIL server, round $round"; tail -20 "$work/checks"; echo "--- server"; head -20 "$work/server"
    exit 1
  fi
  echo "ok server, round $round: $(tail -1 "$work/checks")"
  kill "$server"; wait "$server" || true
  server=
done

want() { # want <name> <got> <expected>
  if [ "$2" = "$3" ]; then echo "ok $1"; return; fi
  echo "FAIL $1: got [$2], want [$3]"; head -5 "$work/errors"; exit 1
}
status() { local code=0; (atto "$1") > /dev/null 2> "$work/errors" || code=$?; echo "$code"; }
want kv_smoke "$(status src/redis_kv_smoke.atto)" 42
want map_guest "$(status src/redis_map_guest.atto)" 42
want actor_guest "$( (atto src/redis_actor_guest.atto) 2> "$work/errors" || true)" 'nil|set|get|delete|nil'
for guest in redis_actor_stdio redis_stdio; do
  want "$guest" "$(printf 'GET\nk1\nSET\nk1\nv1\nGET\nk1\nDEL\nk1\nDEL\nk1\nGET\nk1\n' |
    (atto "guest/$guest.atto") 2> "$work/errors" | tr '\n' ' ' | sed 's/ *$//')" 'READY NIL OK VALUE v1 ONE ZERO NIL'
done
