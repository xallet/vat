#!/usr/bin/env sh
# Conformance tests for the `inventory` operation of the docker and podman adapters
# (webong/ext docs/adr-inventory.md). Every report is checked by validate.py, which is itself
# held to the contract's fixtures. The tests run each adapter three ways:
#
#   - against a stand-in CLI (fake-engine), for the cases a real machine cannot be put in on
#     demand: a hung engine, a refused socket, a container whose image is gone, the bounds;
#   - against the real docker and podman CLIs on this machine, comparing the report with what
#     the CLI itself lists. A context or connection that does not answer must be reported
#     unavailable, never as an empty listing;
#   - with Docker, by creating a stopped and a paused container from an image already present
#     (nothing is pulled) and finding them linked to that image. They are removed afterwards.
#     INVENTORY_LIVE_CONTAINERS=0 skips this.
#
# INVENTORY_DOCKER and INVENTORY_PODMAN name the real CLIs; by default the first on PATH that
# is not a ctx wrapper. A CLI that is not installed is reported and its real-tool tests skipped.
# INVENTORY_SHELL runs the adapters under another shell, such as dash (default: sh).
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/inventory-test.XXXXXX")
cleanup_containers=
cleanup() {
  if [ -n "$cleanup_containers" ]; then
    # shellcheck disable=SC2086
    "$docker" --context "$live_scope" rm -f $cleanup_containers >/dev/null 2>&1 || :
  fi
  rm -rf "$work"
}
trap cleanup EXIT
tab=$(printf '\t')
passed=0
failed=0
skipped=0

ok() { passed=$((passed + 1)); printf 'ok    %s\n' "$1"; }
not_ok() { failed=$((failed + 1)); printf 'FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '      %s\n' "$2"; }
skip() { skipped=$((skipped + 1)); printf 'skip  %s\n' "$1"; }

# run ADAPTER TOOL [VAR=VALUE...] runs an adapter's inventory into $work/report.json and checks
# it against the contract.
run() {
  adapter=$1; tool=$2; shift 2
  if ! env EXT_ADAPTER_REAL_COMMAND="$tool" "$@" "${INVENTORY_SHELL:-sh}" "$root/$adapter/ctx-$adapter" inventory >"$work/report.json" 2>"$work/stderr"; then
    not_ok "$adapter: inventory exits 0" "$(cat "$work/stderr")"
    return 1
  fi
  if ! python3 -I "$here/validate.py" "$work/report.json" 2>"$work/invalid"; then
    not_ok "$adapter: report is valid" "$(cat "$work/invalid")"
    return 1
  fi
}

# expect NAME EXPRESSION checks a Python expression over the last report, bound to `r`, with
# helpers scope(id), images(scope) and instances(scope).
expect() {
  if python3 -I - "$work/report.json" "$2" <<'PY' 2>"$work/expect"; then ok "$1"; else not_ok "$1" "$(cat "$work/expect")"; fi
import json, sys
r = json.load(open(sys.argv[1]))
scope = lambda sid: next(s for s in r["scopes"] if s["id"] == sid)
images = lambda sid: {i["id"]: i for i in r.get("installations", []) if i["scope"] == sid}
instances = lambda sid: {i["id"]: i for i in r.get("instances", []) if i["scope"] == sid}
if not eval(sys.argv[2]):
    print("false: " + sys.argv[2] + "\nreport: " + json.dumps(r)[:1500], file=sys.stderr)
    sys.exit(1)
PY
}

# resolve NAME prints the first NAME on PATH that is not a ctx wrapper.
resolve() {
  old_ifs=$IFS; IFS=:
  for dir in $PATH; do
    candidate=$dir/$1
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      if [ "$(head -c 2 "$candidate")" = '#!' ] && grep -Eq 'ctx"? run ' "$candidate"; then continue; fi
      IFS=$old_ifs; printf '%s' "$candidate"; return 0
    fi
  done
  IFS=$old_ifs
}

image_id() { printf 'sha256:%064d' "$1"; }

# --- the validator agrees with the contract's fixtures
if python3 -I "$here/validate.py" --fixtures >"$work/fixtures" 2>&1; then ok "validator: $(cat "$work/fixtures")"; else not_ok "validator agrees with the fixtures" "$(cat "$work/fixtures")"; fi

# --- the stand-in CLI
fake=$here/fake-engine
for adapter in docker podman; do
  export FAKE_ENGINE="$work/fake-$adapter"
  mkdir -p "$FAKE_ENGINE"
  printf 'main\tunix:///run/main.sock\ndown\tunix:///run/down.sock\nlocked\tunix:///run/locked.sock\n' >"$FAKE_ENGINE/scopes"
  {
    printf 'I\t%s\tpostgres\t16\tsha256:aaa\n' "$(image_id 1)"
    printf 'I\t%s\tregistry.local/db\tlatest\t<none>\n' "$(image_id 1)"
    printf 'I\t%s\t<none>\t<none>\t<none>\n' "$(image_id 2)"
  } >"$FAKE_ENGINE/main.images"
  if [ "$adapter" = docker ]; then
    printf 'c1\nc2\nc3\n' >"$FAKE_ENGINE/main.ids"
    {
      printf 'C\tc1\t%s\trunning\t/db\tpostgres:16\n' "$(image_id 1)"
      printf 'C\tc2\t%s\texited\t/old\tgone:1\n' "$(image_id 9)"
      printf 'C\tc3\t%s\tpaused\t/held\tsha256:2\n' "$(image_id 2)"
    } >"$FAKE_ENGINE/main.inspect"
  else
    {
      # podman prints image IDs without the sha256: prefix
      printf 'C\tc1\t%064d\trunning\tdb\tpostgres:16\n' 1
      printf 'C\tc2\t%064d\texited\told\tgone:1\n' 9
      printf 'C\tc3\t%064d\tpaused\theld\tsha256:2\n' 2
    } >"$FAKE_ENGINE/main.containers"
  fi
  printf 'Cannot connect to the daemon at unix:///run/down.sock. Is the daemon running?\n' >"$FAKE_ENGINE/down.fail"
  printf 'permission denied while trying to connect to the daemon socket at unix:///run/locked.sock\n' >"$FAKE_ENGINE/locked.fail"
  if run "$adapter" "$fake"; then
    expect "$adapter: a scope per $( [ "$adapter" = docker ] && echo context || echo connection ), in order" '[s["id"] for s in r["scopes"]] == ["main", "down", "locked"] and all(s["kind"] == "environment" for s in r["scopes"])'
    expect "$adapter: a listed scope is complete, with its location" 'scope("main")["coverage"] == {"state": "complete"} and scope("main")["location"] == "unix:///run/main.sock"'
    expect "$adapter: an engine that does not answer is unavailable" 'scope("down")["coverage"] == {"state": "unavailable", "reason": "no_device"}'
    expect "$adapter: a refused socket is permission-denied" 'scope("locked")["coverage"] == {"state": "permission-denied", "reason": "permission"}'
    expect "$adapter: one installation per image, keyed by digest" 'sorted(images("main")) == ["image/sha256:%064d" % 1, "image/sha256:%064d" % 2]'
    expect "$adapter: package is the repository and version the tag" 'images("main")["image/sha256:%064d" % 1]["package"] == "postgres" and images("main")["image/sha256:%064d" % 1]["version"] == "16" and images("main")["image/sha256:%064d" % 1]["kind"] == "image"'
    expect "$adapter: every tag and repository digest is kept" 'images("main")["image/sha256:%064d" % 1]["attributes"] == {"tags": ["postgres:16", "registry.local/db:latest"], "repo_digests": ["postgres@sha256:aaa"]}'
    expect "$adapter: a dangling image has no version" '"version" not in images("main")["image/sha256:%064d" % 2] and images("main")["image/sha256:%064d" % 2]["package"] == "<none>"'
    expect "$adapter: a container is linked to its image" 'instances("main")["container/c1"] == {"id": "container/c1", "scope": "main", "kind": "container", "installation": "image/sha256:%064d" % 1, "state": "running", "attributes": {"name": "db", "image": "postgres:16"}}'
    expect "$adapter: a container whose image is gone is not linked" '"installation" not in instances("main")["container/c2"] and instances("main")["container/c2"]["state"] == "stopped"'
    expect "$adapter: a paused container is paused" 'instances("main")["container/c3"]["state"] == "paused" and instances("main")["container/c3"]["installation"] == "image/sha256:%064d" % 2'
    expect "$adapter: scopes that list nothing carry no records" 'not images("down") and not images("locked")'
  fi

  touch "$FAKE_ENGINE/main.containers-fail"
  if run "$adapter" "$fake"; then
    expect "$adapter: a failed container listing makes the scope partial" 'scope("main")["coverage"] == {"state": "partial"} and len(images("main")) == 2 and not instances("main")'
  fi
  rm "$FAKE_ENGINE/main.containers-fail"

  touch "$FAKE_ENGINE/down.sleep"
  start=$(date +%s)
  if run "$adapter" "$fake" EXT_INVENTORY_DEADLINE=2; then
    elapsed=$(( $(date +%s) - start ))
    expect "$adapter: a hung engine is unavailable at the deadline" 'scope("down")["coverage"] == {"state": "unavailable", "reason": "no_device"} and scope("main")["coverage"]["state"] == "complete"'
    if [ "$elapsed" -le 8 ]; then ok "$adapter: the deadline holds (${elapsed}s)"; else not_ok "$adapter: the deadline holds" "took ${elapsed}s"; fi
  fi
  rm "$FAKE_ENGINE/down.sleep"

  printf 'only\t\n' >"$FAKE_ENGINE/scopes"
  awk 'BEGIN { for (i = 1; i <= 20001; i++) printf "I\tsha256:%064d\trepo%d\tv\t<none>\n", i, i }' >"$FAKE_ENGINE/only.images"
  if run "$adapter" "$fake"; then
    expect "$adapter: past a bound the scope is partial and lists what fits" 'scope("only")["coverage"] == {"state": "partial"} and 0 < len(images("only")) <= 20000'
    size=$(wc -c <"$work/report.json" | tr -d ' ')
    if [ "$size" -le 4194304 ]; then ok "$adapter: the report stays within 4 MiB ($size bytes)"; else not_ok "$adapter: the report stays within 4 MiB" "$size bytes"; fi
  fi
  long=$(awk 'BEGIN { while (length(s) < 1100) s = s "x"; print s }')
  printf 'I\t%s\t%s\tv\t<none>\nI\t%s\tshort\tv\t<none>\n' "$(image_id 1)" "$long" "$(image_id 2)" >"$FAKE_ENGINE/only.images"
  if run "$adapter" "$fake"; then
    expect "$adapter: a field over 1,024 bytes drops its record and makes the scope partial" 'scope("only")["coverage"] == {"state": "partial"} and list(images("only")) == ["image/sha256:%064d" % 2]'
  fi

  rm "$FAKE_ENGINE/scopes"
  if run "$adapter" "$fake"; then
    expect "$adapter: with nothing to list scopes from, the default engine is the scope" '[s["id"] for s in r["scopes"]] == ["default"]'
  fi

  if run "$adapter" /nonexistent PATH=/usr/bin:/bin; then
    expect "$adapter: a missing CLI is unsupported, tool_missing" 'r["scopes"] == [dict(r["scopes"][0], coverage={"state": "unsupported", "reason": "tool_missing"})] and not r.get("installations") and not r.get("instances")'
  fi
  unset FAKE_ENGINE
done

# --- the real CLIs
docker=${INVENTORY_DOCKER:-$(resolve docker)}
podman=${INVENTORY_PODMAN:-$(resolve podman)}
live_scope=

# compare ADAPTER TOOL SCOPE-FLAG LIST-SCOPES compares the report with what the CLI lists.
compare() {
  adapter=$1; tool=$2; flag=$3
  shift 3
  "$@" >"$work/scopes" 2>/dev/null || :
  [ -s "$work/scopes" ] || printf 'default\n' >"$work/scopes"
  expect "$adapter: the scopes are the CLI's $(echo "$flag" | sed 's/^--//')s" "[s['id'] for s in r['scopes']] == $(python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read().split()))' <"$work/scopes")"
  while IFS= read -r name; do
    if [ "$name" = default ] && [ "$flag" = --connection ] && ! grep -qx default "$work/scopes.cli" 2>/dev/null; then set --; else set -- "$flag" "$name"; fi
    if "$tool" "$@" image ls --no-trunc --format '{{.ID}}' >"$work/ids" 2>/dev/null; then
      "$tool" "$@" container ls --all --quiet --no-trunc >"$work/containers" 2>/dev/null || :
      want_images=$(python3 -I -c 'import json,sys; print(json.dumps(sorted({"image/" + (i if i.startswith("sha256:") else "sha256:" + i) for i in sys.stdin.read().split()})))' <"$work/ids")
      want_containers=$(python3 -I -c 'import json,sys; print(json.dumps(sorted({"container/" + i for i in sys.stdin.read().split()})))' <"$work/containers")
      expect "$adapter: $name is complete and lists the CLI's images and containers" "scope('$name')['coverage'] == {'state': 'complete'} and sorted(images('$name')) == $want_images and sorted(instances('$name')) == $want_containers"
    else
      expect "$adapter: $name does not answer and is unavailable, listing nothing" "scope('$name')['coverage']['state'] == 'unavailable' and not images('$name') and not instances('$name')"
    fi
  done <"$work/scopes"
}

if [ -n "$docker" ] && [ -x "$docker" ]; then
  printf '# docker: %s\n' "$docker"
  if run docker "$docker"; then
    compare docker "$docker" --context "$docker" context ls --format '{{.Name}}'
  fi
  # Unset, the adapter finds the CLI itself, passing over a ctx wrapper earlier on PATH.
  mkdir -p "$work/wrapper"
  printf '#!/usr/bin/env sh\nexec "$(dirname "$0")/ext" ctx run docker "$@"\n' >"$work/wrapper/docker"
  chmod +x "$work/wrapper/docker"
  cp "$work/report.json" "$work/direct.json"
  if run docker "" PATH="$work/wrapper:$(dirname "$docker"):/usr/bin:/bin"; then
    expect "docker: found past a ctx wrapper on PATH" "[s['id'] for s in r['scopes']] == [s['id'] for s in json.load(open('$work/direct.json'))['scopes']] and r['scopes'][0]['coverage']['state'] != 'unsupported'"
  fi
  if run docker "$work/wrapper/docker" PATH="$work/wrapper:$(dirname "$docker"):/usr/bin:/bin"; then
    expect "docker: a ctx wrapper given as the real command is passed over" "r['scopes'][0]['coverage']['state'] != 'unsupported'"
  fi
  printf '#!/usr/bin/env sh\nBIN_DIR=$(dirname "$0")\nexec "$BIN_DIR/ctx" run docker "$@"\n' >"$work/wrapper/docker"
  if run docker "" PATH="$work/wrapper:$(dirname "$docker"):/usr/bin:/bin"; then
    expect "docker: found past an older ctx wrapper (ctx run) on PATH" "r['scopes'][0]['coverage']['state'] != 'unsupported'"
  fi

  if [ "${INVENTORY_LIVE_CONTAINERS:-1}" = 1 ]; then
    for name in $("$docker" context ls --format '{{.Name}}'); do
      image=$("$docker" --context "$name" image ls --no-trunc --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>' | head -n 1) || :
      if [ -n "$image" ]; then live_scope=$name; break; fi
    done
    if [ -n "$live_scope" ]; then
      image_ref=$image
      image_digest=$("$docker" --context "$live_scope" image inspect --format '{{.Id}}' "$image_ref")
      stopped=$("$docker" --context "$live_scope" create --label ext.inventory.test=1 "$image_ref" true)
      cleanup_containers=$stopped
      if paused=$("$docker" --context "$live_scope" run -d --label ext.inventory.test=1 --entrypoint sleep "$image_ref" 300 2>/dev/null) && "$docker" --context "$live_scope" pause "$paused" >/dev/null; then
        cleanup_containers="$cleanup_containers $paused"
      else
        [ -z "${paused:-}" ] || cleanup_containers="$cleanup_containers $paused"
        paused=
      fi
      if run docker "$docker"; then
        expect "docker: a created container is a stopped instance of $image_ref" "instances('$live_scope')['container/$stopped'] == {'id': 'container/$stopped', 'scope': '$live_scope', 'kind': 'container', 'installation': 'image/$image_digest', 'state': 'stopped', 'attributes': instances('$live_scope')['container/$stopped']['attributes']} and instances('$live_scope')['container/$stopped']['attributes']['image'] == '$image_ref'"
        if [ -n "$paused" ]; then
          expect "docker: a paused container is paused" "instances('$live_scope')['container/$paused']['state'] == 'paused' and instances('$live_scope')['container/$paused']['installation'] == 'image/$image_digest'"
          "$docker" --context "$live_scope" unpause "$paused" >/dev/null
          if run docker "$docker"; then
            expect "docker: a running container is running" "instances('$live_scope')['container/$paused']['state'] == 'running'"
          fi
        else
          skip "docker: paused and running containers ($image_ref has no sleep)"
        fi
      fi
    else
      skip "docker: live containers (no engine with a tagged image; nothing is pulled)"
    fi
  else
    skip "docker: live containers (INVENTORY_LIVE_CONTAINERS=0)"
  fi
else
  skip "docker: the real CLI (not installed)"
fi

if [ -n "$podman" ] && [ -x "$podman" ]; then
  printf '# podman: %s\n' "$podman"
  if run podman "$podman"; then
    "$podman" system connection list --format '{{.Name}}' >"$work/scopes.cli" 2>/dev/null || :
    compare podman "$podman" --connection "$podman" system connection list --format '{{.Name}}'
  fi
else
  skip "podman: the real CLI (not installed)"
fi

printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
[ "$failed" -eq 0 ]
