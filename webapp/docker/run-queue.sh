#!/usr/bin/env bash
# Lets Claude (in the claude.ai chat, which has no Docker) run the Docker test
# suite on this Mac and read the results. Start it once in a Terminal tab:
#   webapp/docker/run-queue.sh
# and leave it running; Ctrl-C stops it.
#
# Claude writes a request file into webapp/e2e-artifacts/queue/ (one line,
# e.g. "test drill-down"); this runs `docker/e2e.sh <that>` and writes
# <request>.log (full output) and <request>.exit (exit code) beside it.
#
# Deliberately narrow: only these subcommands, and arguments made of plain
# test-name characters. No shell evaluation of request contents, so a request
# can't run anything else on this Mac.
set -uo pipefail
cd "$(dirname "$0")/.."            # webapp/
queue="e2e-artifacts/queue"
mkdir -p "$queue"
allowed=" test shots prod doctor "
arg_re='^[A-Za-z0-9._/=:@-]+$'

echo "[run-queue] Watching webapp/$queue for requests (Ctrl-C to stop)."
while true; do
  for req in "$queue"/*.req; do
    [ -e "$req" ] || break
    base="${req%.req}"; id="$(basename "$base")"
    mv "$req" "$base.running" 2>/dev/null || continue
    line="$(head -n1 "$base.running" | tr -d '\r')"
    read -r -a words <<< "$line"
    cmd="${words[0]:-}"
    ok=1
    case "$allowed" in *" $cmd "*) ;; *) ok=0 ;; esac
    # (macOS bash 3.2 + set -u: only expand the arg slice when there is one)
    if [ "${#words[@]}" -gt 1 ]; then
      for a in "${words[@]:1}"; do [[ "$a" =~ $arg_re ]] || ok=0; done
    fi
    if [ "$ok" != 1 ]; then
      echo "rejected: only test|shots|prod|doctor with plain test-name arguments" > "$base.log"
      echo 2 > "$base.exit"; rm -f "$base.running"
      echo "[run-queue] $(date '+%H:%M:%S') REJECTED $id: $line"
      continue
    fi
    echo "[run-queue] $(date '+%H:%M:%S') running $id: e2e.sh $line"
    docker/e2e.sh "${words[@]}" > "$base.log" 2>&1
    code=$?
    echo "$code" > "$base.exit"; rm -f "$base.running"
    echo "[run-queue] $(date '+%H:%M:%S') finished $id (exit $code)"
  done
  sleep 2
done
