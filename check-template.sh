#!/usr/bin/env bash
set -Eeuo pipefail
cd -- "$(dirname -- "$0")"

platform=${SWHURL_PLATFORM:-/home/sam/ghq/github.com/samclement/swhurl-platform}
renderer=13339625f878ad3ad060bebca22fb185df502c92
baseline=12b4daac5176974957af60a86c499a60e2de7ada
contract=$platform/v2/contract/stacks.json
name=smoke-app
description='Check "quotes" and $dollars'

if [[ $(git -C "$platform" rev-parse HEAD) != "$renderer" ||
      -n $(git -C "$platform" status --porcelain -- v2) ]]; then
    echo "Need the pinned local platform renderer $renderer with no changes under v2" >&2
    exit 1
fi

work=$(mktemp -d)
container= image=
cleanup() {
    local status=$?
    if [[ -n $container ]]; then
        if (( status != 0 )); then podman logs "$container" >&2 || true; fi
        podman rm -f "$container" >/dev/null || true
    fi
    if [[ -n $image ]]; then podman image rm "$image" >/dev/null || true; fi
    rm -rf -- "$work"
}
trap cleanup EXIT

echo '== Renovate Micronaut file matching =='
cat > "$work/check-renovate.go" <<'GO'
package main

import (
	"encoding/json"
	"log"
	"os"
	"regexp"
	"strings"
)

func main() {
	data, err := os.ReadFile("renovate-preset.json")
	if err != nil {
		log.Fatal(err)
	}
	var preset struct {
		CustomManagers []struct {
			DepNameTemplate     string
			ManagerFilePatterns []string
		}
	}
	if err := json.Unmarshal(data, &preset); err != nil {
		log.Fatal(err)
	}
	for _, manager := range preset.CustomManagers {
		if manager.DepNameTemplate != "io.micronaut.platform:micronaut-platform" {
			continue
		}
		if len(manager.ManagerFilePatterns) != 1 {
			log.Fatal("expected one Micronaut file pattern")
		}
		pattern := manager.ManagerFilePatterns[0]
		if len(pattern) < 2 || !strings.HasPrefix(pattern, "/") || !strings.HasSuffix(pattern, "/") {
			log.Fatal("expected a slash-delimited Micronaut file pattern")
		}
		matcher := regexp.MustCompile(pattern[1 : len(pattern)-1])
		for _, tc := range []struct {
			path string
			want bool
		}{
			{"gradle.properties", true},
			{"app/gradle.properties", true},
			{"template/gradle.properties.tmpl", true},
			{"template/not-gradle.properties.tmpl", false},
			{"template/gradleXproperties.tmpl", false},
			{"template/gradle.propertiesXtmpl", false},
			{"template/gradle.properties.tmpl.bak", false},
		} {
			if got := matcher.MatchString(tc.path); got != tc.want {
				log.Fatalf("Micronaut matcher for %q = %t, want %t", tc.path, got, tc.want)
			}
		}
		return
	}
	log.Fatal("missing Micronaut custom manager")
}
GO
GOTOOLCHAIN=local GOPROXY=off go run "$work/check-renovate.go"

git clone --quiet --no-local --revision="$baseline" . "$work/copier-source"
revision=$(git -C "$work/copier-source" rev-parse --verify HEAD)
test "$revision" = "$baseline"
GOTOOLCHAIN=local CGO_ENABLED=0 GOPROXY=off go build -C "$platform/v2" -trimpath -o "$work/swhurl-v2" ./cmd/swhurl-v2
cli=$work/swhurl-v2

render() {
    "$cli" app-template render --template template --contract "$contract" --stack kotlin \
        --type "$1" --app "$name" --description "$description" --out "$2"
}
if render scheduled-job "$work/refused" >"$work/refusal" 2>&1; then
    echo 'The renderer unexpectedly accepted scheduled-job' >&2
    exit 1
fi
grep -F 'type "scheduled-job" is not offered for stack "kotlin"' "$work/refusal"
test ! -e "$work/refused"

for type in api worker; do
    app=$work/$type
    old=$work/copier-$type
    echo "== $type: render, names, declaration and Copier parity =="
    render "$type" "$app"
    "$cli" names --catalogue "$platform/v2/contract/names.json" --app-dir "$app"
    "$cli" image-declaration --app-dir "$app" > "$work/$type.label"
    "$cli" declaration --label "$work/$type.label" --app "$name" --team demo --exposure private

    answers=$(python3 - "$contract" "$type" <<'PY'
import json, sys
from pathlib import Path
answers = json.loads(Path(sys.argv[1]).read_text())['types'][sys.argv[2]]['answers']
for key in ('kind', 'database', 'api'):
    print(f'{key}={answers[key]}')
PY
)
    data=()
    while IFS= read -r answer; do data+=(--data "$answer"); done <<< "$answers"
    uvx --offline copier@9.18.2 copy --quiet --defaults --vcs-ref "$baseline" \
        --data "app_name=$name" --data "description=$description" "${data[@]}" "$work/copier-source" "$old"

    # Only the separate fixture claims provenance; the working-tree render stays metadata-free.
    mkdir "$work/seed-$type"
    python3 - "$app" "$old" "$work/seed-$type" "$revision" "$answers" <<'PY'
import sys
from pathlib import Path

app, old, fixture = map(Path, sys.argv[1:4])
revision, answers = sys.argv[4:]
answers = dict(line.split('=', 1) for line in answers.splitlines())
name = '.copier-answers.yml'
metadata = fixture / name

def create_metadata():
    with metadata.open('x', encoding='utf-8') as out:
        out.write(f'_commit: {revision}\n')
        for key, value in answers.items():
            out.write(f'{key}: {value}\n')

create_metadata()
original = metadata.read_bytes()
try:
    create_metadata()
except FileExistsError:
    pass
else:
    raise AssertionError('creator must refuse an existing answers file')
assert metadata.read_bytes() == original, 'collision changed the existing answers file'

# Read the plain, unquoted lines the pinned seed workflow reads. Compare each answer to Copier.
legacy = dict(line.split(': ', 1) for line in (old / name).read_text().splitlines() if ': ' in line)
expected = f'_commit: {revision}\n' + ''.join(f'{key}: {legacy[key]}\n' for key in answers)
assert metadata.read_text() == expected, 'seed metadata does not match the pinned revision and answers'

for path in app.rglob('*'):
    if path.is_file():
        relative = path.relative_to(app)
        peer = old / relative
        assert peer.is_file(), relative
        assert bool(path.stat().st_mode & 0o111) == bool(peer.stat().st_mode & 0o111), relative

# The historical Copier caller predates the immutable workflow pin.
caller = '.github/workflows/container.yml'
uses = b'    uses: samclement/swhurl-app-template-kotlin/.github/workflows/app.yml@'
old_pin = uses + b'v0.2.25\n'
new_pin = uses + b'ab963c6a36d1a2ba94e31038fa8955be76c168f3 # v0.2.26\n'
old_lines = (old / caller).read_bytes().splitlines(keepends=True)
assert old_lines.count(old_pin) == 1, 'expected exactly one historical workflow pin'
assert (app / caller).read_bytes().splitlines(keepends=True).count(new_pin) == 1, \
    'expected exactly one released workflow pin'
old_lines[old_lines.index(old_pin)] = new_pin
(old / caller).write_bytes(b''.join(old_lines))
PY
    rm -- "$old/.copier-answers.yml"
    diff -ru --no-dereference -- "$old" "$app"
done

stays_running() {
    for _ in {1..4}; do
        sleep 1
        [[ $(podman inspect -f '{{.State.Running}}' "$container") = true ]] || return 1
    done
}
wait_for_health() {
    local deadline=$((SECONDS + 120))
    while (( SECONDS < deadline )); do
        if curl -fsS --max-time 1 "http://$address$health" >/dev/null 2>&1; then return; fi
        sleep 1
    done
    echo "No response from $health within the startup allowance" >&2
    return 1
}
sqlite_rows() {
    python3 - "$work/data" "$work/before.json" "$1" <<'PY'
import json, shutil, sqlite3, sys, tempfile
from pathlib import Path

data, before = map(Path, sys.argv[1:3])
with tempfile.TemporaryDirectory() as snapshot:
    shutil.copytree(data, snapshot, dirs_exist_ok=True)
    with sqlite3.connect(Path(snapshot) / 'app.db') as db:
        migrations = [list(row) for row in db.execute('SELECT name FROM schema_migrations ORDER BY name')]
        events = [list(row) for row in db.execute('SELECT * FROM events ORDER BY rowid')]
if sys.argv[3] == 'before':
    assert migrations and events, 'startup did not migrate and write data'
    before.write_text(json.dumps([migrations, events]))
else:
    prior_migrations, prior_events = json.loads(before.read_text())
    assert migrations == prior_migrations, 'migrations changed after restart'
    assert events[:len(prior_events)] == prior_events, 'data did not survive restart'
    assert len(events) > len(prior_events), 'application did not write after restart'
PY
}

labelled_dockerfile() {
    local label value
    label=$(cat "$2")
    value=${label#*=}
    cat "$1/Dockerfile"
    # Podman expands dollars in --label values. Single-quote the Dockerfile value instead.
    printf "\nLABEL %s='%s'\n" "${label%%=*}" "${value//\'/\'\\\'\'}"
}
check_image_label() {
    podman image inspect -f 'platform.swhurl.com/declaration={{index .Config.Labels "platform.swhurl.com/declaration"}}' "$image" |
        cmp "$1" -
}

echo '== local declaration label transport =='
mkdir "$work/label-probe"
printf 'FROM scratch\n' > "$work/label-probe/Dockerfile"
cat > "$work/probe.label" <<'EOF'
platform.swhurl.com/declaration={"description":"Check \"quotes\", O'Brien, \\slashes and $dollars"}
EOF
labelled_dockerfile "$work/label-probe" "$work/probe.label" > "$work/Dockerfile"
image=localhost/kotlin-template-check:${work##*.}-label-probe
podman build --platform linux/amd64 --pull=never --network=none -f "$work/Dockerfile" -t "$image" "$work/label-probe"
check_image_label "$work/probe.label"
podman image rm "$image" >/dev/null
image=

for type in api worker; do
    app=$work/$type
    image=localhost/kotlin-template-check:${work##*.}-$type
    echo "== $type: Gradle check, shadowJar, copyAgent and image build =="
    labelled_dockerfile "$app" "$work/$type.label" > "$work/Dockerfile"
    podman build --platform linux/amd64 --pull=never -f "$work/Dockerfile" -t "$image" "$app"
    check_image_label "$work/$type.label"
    labels=$(podman image inspect -f '{{json .Config.Labels}}' "$image")
    python3 - "$labels" "$app" <<'PY'
import base64, json, sys
from pathlib import Path

labels, app = sys.argv[1:]
labels, app = json.loads(labels), Path(app)
key = 'platform.swhurl.com/declaration'
expected = dict(line.removeprefix('swhurl.').split('=', 1) for line in
                (app / 'gradle.properties').read_text().splitlines() if line.startswith('swhurl.'))
doc = json.loads(labels[key])
web = expected['kind'] == 'web'
offers_api = expected['api'] == 'openapi'
assert doc['schemaVersion'] == 2
assert doc['runtime'] == ({'kind': 'web', 'uid': 65532, 'port': 8080, 'healthPath': '/healthz'}
                          if web else {'kind': 'worker', 'uid': 65532}), doc['runtime']
assert doc.get('database') == ('sqlite' if expected['database'] == 'sqlite' else None)
assert doc['publishes'] == (['visited'] if web else ['worked'])
assert doc['telemetry'] is True and doc['memoryMiB'] == 192 and 'secrets' not in doc
assert doc.get('apiPath') == ('/openapi.yaml' if offers_api else None)
want = {'events': (app / 'src/main/resources/asyncapi.yaml').read_bytes(),
        'flags': (json.dumps({'shout': {'type': 'boolean', 'description': 'Say hello in capitals',
                                      'default': False, 'staging': True}}, indent=2) + '\n').encode()}
if offers_api:
    want['api'] = (app / 'src/main/resources/openapi.yaml').read_bytes()
assert {key: base64.b64decode(value, validate=True) for key, value in doc['documents'].items()} == want
PY

    echo "== $type: read-only runtime smoke =="
    field() { sed -n "s/^$1: *//p" "$app/swhurl.yaml"; }
    args=(--read-only --read-only-tmpfs=false --tmpfs /tmp)
    port=$(field port)
    health=$(field healthPath)
    database=$(field database)
    if [[ $database = sqlite ]]; then
        mkdir -m 1777 "$work/data"
        args+=(-v "$work/data:/data" -e DATABASE_PATH=/data/app.db)
    fi
    if [[ -n $port ]]; then args+=(-p "127.0.0.1::$port"); fi
    container=$(podman run -d "${args[@]}" "$image")
    if [[ -n $port ]]; then
        address=$(podman port "$container" "$port/tcp")
        wait_for_health
        curl -fsS --max-time 5 "http://$address/" >/dev/null
    fi
    stays_running
    if [[ $database = sqlite ]]; then
        podman stop "$container" >/dev/null
        sqlite_rows before
        podman start "$container" >/dev/null
        wait_for_health
        curl -fsS --max-time 5 "http://$address/" >/dev/null
        stays_running
        podman stop "$container" >/dev/null
        sqlite_rows after
        echo 'SQLite migrations, writes and restart persistence passed'
    fi
    podman rm -f "$container" >/dev/null
    container=
    podman image rm "$image" >/dev/null
    image=
    echo "== $type: passed =="
done
