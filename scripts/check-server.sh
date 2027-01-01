#!/bin/bash
# Runs the round-trip tests of Nolla's main branch against the newest published Inbox Zero, with made-up mail.
# Says OK: or ALERT: in its first line. Does nothing when that version has passed before; --again runs it anyway.
# Needs Homebrew's postgresql@16, redis, node and jq.
set -uo pipefail
export PATH=/opt/homebrew/bin:/opt/homebrew/opt/postgresql@16/bin:/usr/bin:/bin:/usr/sbin:/sbin
repo=$(cd "$(dirname "$0")/.." && pwd)
home=~/Library/Caches/nolla-server-check port=3018 image=elie222/inbox-zero
mkdir -p "$home" && cd "$home" || exit 1

say() { echo "$1"; [ -z "${2:-}" ] || tail -n 12 "$2" | cut -c1-200; exit 0; }

# One at a time. A lock whose owner is gone does not count.
if [ -f pid ] && kill -0 "$(cat pid)" 2>/dev/null; then say "OK: another check is still running"; fi
# Set before the lock is written, so that every way out removes it.
server=
stop() {
  if [ -n "$server" ]; then
    kill -INT "$server" 2>/dev/null
    for _ in {1..20}; do pgrep -f "$home/inbox-zero" >/dev/null || break; sleep 1; done
    pkill -9 -f "$home/inbox-zero"
  fi
  rm -f pid
}
trap stop EXIT
echo $$ > pid

registry() { curl -sfL --max-time 30 -H "Authorization: Bearer $token" -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json" "https://ghcr.io/v2/$image/$1"; }
token=$(curl -sf --max-time 30 "https://ghcr.io/token?scope=repository:$image:pull" | jq -r .token)
manifest=$(registry manifests/latest | jq -r '.manifests[] | select(.platform.architecture == "arm64").digest')
config=$(registry "manifests/$manifest" | jq -r .config.digest)
sha=$(registry "blobs/$config" | jq -r '.config.Labels["org.opencontainers.image.revision"]')
[[ $sha =~ ^[0-9a-f]{40}$ ]] || say "ALERT: could not read the version of the newest Inbox Zero image, so it is not checked"
short=${sha:0:7}
[ "${1:-}" != --again ] && [ "$(cat passed 2>/dev/null)" = "$sha" ] && say "OK: nothing new, Inbox Zero $short passed before"

{
  [ -d inbox-zero ] || git clone -q --depth 1 "https://github.com/$image" inbox-zero
  [ -d nolla ] || git clone -q "$repo" nolla
  git -C inbox-zero fetch -q --depth 1 origin "$sha" && git -C inbox-zero checkout -qf "$sha" &&
  git -C nolla fetch -q "$repo" main && git -C nolla checkout -qf --detach FETCH_HEAD
} > setup.log 2>&1 || say "ALERT: could not get the sources, so Inbox Zero $short is not checked" setup.log

rm -rf inbox-zero/.context/local-dev
(cd inbox-zero && npx -y -p node@24 -p pnpm@10 -- pnpm install --frozen-lockfile) >> setup.log 2>&1 || say "ALERT: Inbox Zero $short did not install, so it is not checked" setup.log
(cd "$home/inbox-zero" && exec npx -y -p node@24 -p pnpm@10 -- node --import "$home/inbox-zero/node_modules/tsx/dist/loader.mjs" "$home/inbox-zero/apps/web/scripts/local-dev.ts" --port $port) > server.log 2>&1 &
server=$!
for _ in {1..150}; do curl -sf -m 5 -o /dev/null "http://localhost:$port/login" && break; kill -0 $server 2>/dev/null || break; sleep 2; done
curl -sf -m 10 -o /dev/null "http://localhost:$port/login" || say "ALERT: Inbox Zero $short did not start here, so it is not checked" server.log

# A second try, since a busy Mac can make a test wait too long.
for try in 1 2; do
  if (cd nolla && NOLLA_TEST_SERVER="http://localhost:$port" NOLLA_TEST_COOKIE_FILE="$home/cookie" swift test --filter LocalStack) > tests.log 2>&1 && grep -q 'Test run with [1-9]' tests.log; then
    echo "$sha" > passed
    say "OK: Nolla works with Inbox Zero $short, $(grep -o 'Test run with.*' tests.log | tail -1)"
  fi
done
grep -E 'error:|✘ Test [a-z]' tests.log | sort -u > failed.log
say "ALERT: Nolla fails with Inbox Zero $short, which the server installs at its next update. Logs: $home" failed.log
