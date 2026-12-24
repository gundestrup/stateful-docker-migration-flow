#!/bin/bash
# Before/after migration test against a REAL dockerd (docker-in-docker).
# Snapshots `docker inspect` of awkward containers, migrates them with the
# unmocked tools, and requires the recreated container to match. Failures are
# collected rather than aborting, so one run reports every broken property.
set -euo pipefail

export DOCKER_HOST=unix:///var/run/docker.sock
export SDMF_SETTLE_SECONDS=2

repo_dir=$(cd "$(dirname "$0")/.." && pwd -P)
test_tmp=$(mktemp -d)
failures=0

pass() { printf 'ok   - %s\n' "$1"; }
flunk() {
  printf 'FAIL - %s\n' "$1"
  failures=$((failures + 1))
}
check() {
  local description="$1"
  shift
  if "$@"; then pass "$description"; else flunk "$description"; fi
}

# The image's `dind` wrapper sets up nested cgroups, without which containers
# with CPU, memory, or PID limits cannot start.
dind dockerd >/tmp/dockerd.log 2>&1 &
dockerd_pid=$!
trap 'kill "$dockerd_pid" 2>/dev/null || true; wait "$dockerd_pid" 2>/dev/null || true' EXIT
tries=0
until docker version >/dev/null 2>&1; do
  tries=$((tries + 1))
  if [[ "$tries" -ge 300 ]]; then
    tail -40 /tmp/dockerd.log >&2
    printf 'dockerd did not start\n' >&2
    exit 1
  fi
  sleep 0.2
done

rootfs="$test_tmp/rootfs"
mkdir -p "$rootfs/bin" "$rootfs/lib"
cp /bin/busybox "$rootfs/bin/busybox"
cp /lib/ld-musl-*.so.1 "$rootfs/lib/"
for applet in sh sleep cat env test; do
  ln -s busybox "$rootfs/bin/$applet"
done
tar -C "$rootfs" -cf - . | docker import - sdmf-e2e >/dev/null
docker network create --subnet 172.30.0.0/24 fidelity-net >/dev/null

# Everything the migration promises to preserve, minus what it changes on
# purpose (logger, Compose labels) and what the daemon generates.
snapshot() {
  docker inspect "$1" | jq -S '.[0] | (.Name | ltrimstr("/")) as $name | .Id[0:12] as $id | {
    image: .Config.Image, env: ((.Config.Env // []) | sort), cmd: .Config.Cmd,
    entrypoint: .Config.Entrypoint, user: .Config.User, workdir: .Config.WorkingDir,
    healthcheck: .Config.Healthcheck, stop_timeout: .Config.StopTimeout,
    hostname: (if .Config.Hostname == $id or (.HostConfig.NetworkMode | startswith("container:")) then null else .Config.Hostname end),
    labels: (.Config.Labels // {} | with_entries(select(.key | startswith("com.docker.compose.") | not))),
    restart: .HostConfig.RestartPolicy, ports: (.HostConfig.PortBindings // {}),
    tmpfs: (.HostConfig.Tmpfs // {}), init: (.HostConfig.Init // false),
    cpus: .HostConfig.NanoCpus, cpu_shares: .HostConfig.CpuShares, cpuset: .HostConfig.CpusetCpus,
    pids: (.HostConfig.PidsLimit // 0), memory: .HostConfig.Memory,
    memory_swap: .HostConfig.MemorySwap, memory_reservation: .HostConfig.MemoryReservation,
    oom_score_adj: .HostConfig.OomScoreAdj, gpus: ((.HostConfig.DeviceRequests // []) | map(.Options = (.Options // {}))),
    mounts: (.Mounts | map({Type, Source, Destination, RW, Propagation,
      selinux: (if .Type == "bind" then (.Mode | split(",") | map(select(. == "z" or . == "Z"))) else [] end)}) | sort_by(.Destination)),
    networks: ((.NetworkSettings.Networks // {}) | with_entries(.value |= {
      ip: (.IPAMConfig.IPv4Address // null), links: (.Links // []),
      aliases: ((.Aliases // []) | map(select(. != $name and . != $id)) | unique)}))
  }'
}

export_one() {
  "$repo_dir/lib/list_containers.sh" --compose-dir "$1" --container-dirs "$2" >/dev/null
}
recreate() {
  printf 'RECREATE\n' | "$repo_dir/sdmf" recreate "$1" "$2" >"$test_tmp/recreate.log" 2>&1
}
is_running() { [[ "$(docker inspect "$1" --format '{{.State.Running}}' 2>/dev/null)" = 'true' ]]; }
id_of() { docker inspect "$1" --format '{{.Id}}' 2>/dev/null || true; }

# Compare property by property so a failure names what was lost.
compare_snapshots() {
  local label="$1" before="$2" after="$3" key
  for key in $(jq -r 'keys[]' "$before"); do
    if diff -u <(jq -S --arg k "$key" '.[$k]' "$before") \
      <(jq -S --arg k "$key" '.[$k]' "$after") >"$test_tmp/diff" 2>&1; then
      pass "$label: $key preserved"
    else
      flunk "$label: $key changed"
      sed -n '3,$s/^/         /p' "$test_tmp/diff"
    fi
  done
}

stacks="$test_tmp/stacks"
bind_dir="$test_tmp/bind"
mkdir -p "$bind_dir"

printf '\n# Values and settings survive migration\n'
docker run -d --stop-timeout 1 --name fid-db --network fidelity-net sdmf-e2e /bin/sleep 6000 >/dev/null
# shellcheck disable=SC1003,SC2016 # literal $ and backslashes are the point
docker run -d --stop-timeout 1 --name fid-app --network fidelity-net --ip 172.30.0.9 \
  --network-alias web --network-alias api --link fid-db:database \
  --tmpfs /scratch:size=8m,mode=1770 --init --cpus 0.5 --cpu-shares 512 --cpuset-cpus 0 \
  --pids-limit 77 -m 64m --memory-swap 96m --memory-reservation 32m --oom-score-adj 100 \
  -v "$bind_dir:/bind:z" -v "$bind_dir:/slave:ro,rslave" -v fid_data:/data -p 127.0.0.1:18080:80 \
  -e 'DOLLAR=pa$HOME-x${HOME}$$y' -e 'HASH=a #b' -e "SINGLE='quoted'" -e 'DOUBLE="quoted"' \
  -e "MIXED=it's \"\$5\" \\n #x" -e 'BACKSLASH=C:\new\' -e "ESCAPED=a\\'b\"\$HOME\\\\c" \
  -e 'SPACES=  padded  ' -e 'EMPTY=' -e 'JSON={"a":"$b"}' \
  --label 'rule=^x$HOME$' --label 'key.$HOME=v' \
  --health-cmd 'test -n "$HOSTNAME"
test -d /data' --health-interval 30s \
  sdmf-e2e /bin/sh -c 'V=inner
echo "V=$V"

exec sleep 6000' >/dev/null
snapshot fid-app > "$test_tmp/before.json"
if export_one "$stacks" fid-app && recreate "$stacks" fid-app; then
  pass 'fid-app: export and recreate succeed'
  snapshot fid-app > "$test_tmp/after.json"
  compare_snapshots fid-app "$test_tmp/before.json" "$test_tmp/after.json"
  check 'fid-app: still running' is_running fid-app
  check 'fid-app: script variable not expanded by Compose' grep -Fxq 'V=inner' <(docker logs fid-app 2>&1)
else
  flunk 'fid-app: export and recreate succeed'
fi

printf '\n# Environment names that are not shell identifiers\n'
docker run -d --stop-timeout 1 --name fid-names -e discovery.type=single-node -e dash-name=1 \
  sdmf-e2e /bin/sleep 6000 >/dev/null
snapshot fid-names > "$test_tmp/before.json"
if export_one "$stacks" fid-names && recreate "$stacks" fid-names; then
  snapshot fid-names > "$test_tmp/after.json"
  compare_snapshots fid-names "$test_tmp/before.json" "$test_tmp/after.json"
else
  flunk 'fid-names: export and recreate succeed'
fi

printf '\n# Legacy links on the default bridge\n'
docker run -d --stop-timeout 1 --name fid-legacy-db sdmf-e2e /bin/sleep 6000 >/dev/null
docker run -d --stop-timeout 1 --name fid-legacy --link fid-legacy-db:database sdmf-e2e /bin/sleep 6000 >/dev/null
links_before=$(docker inspect fid-legacy | jq -c '.[0].HostConfig.Links')
if export_one "$stacks" fid-legacy && recreate "$stacks" fid-legacy; then
  links_after=$(docker inspect fid-legacy | jq -c '.[0].HostConfig.Links')
  check "legacy link preserved ($links_before -> $links_after)" \
    grep -Fq '/fid-legacy-db:/fid-legacy/database' <<< "$links_after"
else
  flunk 'legacy-link container migrates'
fi

printf '\n# GPU request (created, never started: no GPU here)\n'
docker create --name fid-gpu --gpus all sdmf-e2e /bin/sleep 6000 >/dev/null
snapshot fid-gpu > "$test_tmp/before.json"
if export_one "$stacks" fid-gpu; then
  docker rm fid-gpu >/dev/null
  if docker compose -f "$stacks/fid-gpu/fid-gpu.docker-compose.yml" create >/dev/null 2>&1; then
    snapshot fid-gpu > "$test_tmp/after.json"
    compare_snapshots fid-gpu "$test_tmp/before.json" "$test_tmp/after.json"
  else
    flunk 'fid-gpu: generated Compose creates a container'
  fi
else
  flunk 'fid-gpu: export succeeds'
fi

printf '\n# A failed recreate keeps the original container\n'
docker tag sdmf-e2e fid-gone:1
docker run -d --stop-timeout 1 --name fid-lost fid-gone:1 /bin/sleep 6000 >/dev/null
export_one "$stacks" fid-lost
docker rmi -f fid-gone:1 >/dev/null
lost_id=$(id_of fid-lost)
if recreate "$stacks" fid-lost; then flunk 'recreate reports a missing image'; else pass 'recreate reports a missing image'; fi
check 'original container survives a missing image' test "$(id_of fid-lost)" = "$lost_id"
check 'original container runs again after rollback' is_running fid-lost

docker run -d --stop-timeout 1 --name fid-crash --restart unless-stopped sdmf-e2e /bin/sleep 6000 >/dev/null
export_one "$stacks" fid-crash
# `cat 6000` exits 1 immediately: a replacement that starts and then dies.
sed -i 's|"/bin/sleep"|"/bin/cat"|' "$stacks/fid-crash/fid-crash.docker-compose.yml"
crash_id=$(id_of fid-crash)
if recreate "$stacks" fid-crash; then flunk 'recreate reports a crashing replacement'; else pass 'recreate reports a crashing replacement'; fi
check 'original container survives a crashing replacement' test "$(id_of fid-crash)" = "$crash_id"
check 'original container runs again after a crash' is_running fid-crash

docker run -d --stop-timeout 1 --name fid-term sdmf-e2e /bin/sleep 6000 >/dev/null
export_one "$stacks" fid-term
term_id=$(id_of fid-term)
SDMF_SETTLE_SECONDS=4 "$repo_dir/sdmf" recreate "$stacks" fid-term <<< RECREATE >/dev/null 2>&1 &
sdmf_pid=$!
tries=0
until [[ "$(id_of fid-term)" != "$term_id" ]] && is_running fid-term; do
  tries=$((tries + 1))
  [[ "$tries" -lt 100 ]] || break
  sleep 0.1
done
kill -TERM "$sdmf_pid"
wait "$sdmf_pid" || true
check 'original container restored after an interrupt' test "$(id_of fid-term)" = "$term_id"
check 'original container runs again after an interrupt' is_running fid-term

export_one "$stacks" fid-db
recreate "$stacks" fid-db || true
first_id=$(id_of fid-db)
check 'an already migrated container can be recreated again' recreate "$stacks" fid-db
check 'second recreate produced a running replacement' is_running fid-db
if [[ "$(id_of fid-db)" != "$first_id" ]]; then pass 'second recreate replaced the container'; else flunk 'second recreate replaced the container'; fi

docker run -d --stop-timeout 1 --rm --name fid-autorm sdmf-e2e /bin/sleep 6000 >/dev/null
export_one "$stacks" fid-autorm
if recreate "$stacks" fid-autorm; then flunk 'recreate refuses a --rm container'; else pass 'recreate refuses a --rm container'; fi
check '--rm container left untouched' is_running fid-autorm

leftovers=$(docker ps -a --format '{{.Names}}' | grep -F 'sdmf-backup' || true)
check 'no backup containers left behind' test -z "$leftovers"
docker ps -aq | xargs docker rm -f >/dev/null

printf '\n# Shared network namespace: dependency migrated first\n'
netns_stacks="$test_tmp/netns"
docker run -d --stop-timeout 1 --name fid-vpn sdmf-e2e /bin/sleep 6000 >/dev/null
docker run -d --stop-timeout 1 --name fid-priv --network container:fid-vpn sdmf-e2e /bin/sleep 6000 >/dev/null
"$repo_dir/sdmf" next "$netns_stacks" >/dev/null </dev/null
check 'dependency recreates' recreate "$netns_stacks" fid-vpn
"$repo_dir/sdmf" next "$netns_stacks" >/dev/null </dev/null
check 'dependent recreates after its dependency was replaced' recreate "$netns_stacks" fid-priv
check 'dependent is running' is_running fid-priv
check 'dependent joined the new dependency' test \
  "$(docker inspect fid-priv --format '{{.HostConfig.NetworkMode}}')" = "container:$(id_of fid-vpn)"
docker ps -aq | xargs docker rm -f >/dev/null

printf '\n# One unconvertible container does not block the others\n'
docker run -d --stop-timeout 1 --name fid-a-bad -e $'MULTI=line1\nline2' sdmf-e2e /bin/sleep 6000 >/dev/null
docker run -d --stop-timeout 1 --name fid-b-good sdmf-e2e /bin/sleep 6000 >/dev/null
if "$repo_dir/sdmf" export-all "$test_tmp/all" </dev/null >/dev/null 2>&1; then
  flunk 'export-all reports the failure'
else
  pass 'export-all reports the failure'
fi
check 'export-all still exports the others' test -f "$test_tmp/all/fid-b-good/fid-b-good.docker-compose.yml"
"$repo_dir/sdmf" next "$test_tmp/one" </dev/null >/dev/null 2>&1 || true
"$repo_dir/sdmf" next "$test_tmp/one" </dev/null >/dev/null 2>&1 || true
check 'next moves past the failed container' test -f "$test_tmp/one/fid-b-good/fid-b-good.docker-compose.yml"
if final=$("$repo_dir/sdmf" next "$test_tmp/one" </dev/null 2>&1); then
  flunk 'next exits non-zero while a failed container remains'
else
  pass 'next exits non-zero while a failed container remains'
fi
check 'next names the failed container' grep -Fq 'fid-a-bad' <<< "$final"

printf '\n'
if [[ "$failures" -gt 0 ]]; then
  printf 'E2E FIDELITY FAILED: %s check(s)\n' "$failures"
  exit 1
fi
printf 'E2E FIDELITY PASSED\n'
