# swhurl app template (Kotlin, Micronaut)

A minimal [Micronaut](https://micronaut.io/) service in Kotlin that runs on the [swhurl platform](https://github.com/samclement/swhurl-platform) as it is: OpenTelemetry traces and metrics, JSON logs, a health endpoint and a small image published to GHCR on every push.

## Start a new app

The platform console and `make app-repo` still use the previously published Copier revision. This
checkout and its Template workflow use the Go renderer, but production is not cut over. To create
an app with the current platform, use **New app** → stack **kotlin**, or from a checkout of the platform:

```bash
make app-repo NAME=<app> STACK=kotlin ANSWERS="kind=web database=sqlite"
```

Either creates the public repository `samclement/<app>`, waits for its first image and adds it to staging ([start a new app](https://github.com/samclement/swhurl-platform/blob/main/docs/apps.md#start-a-new-app)). From then on every push to `main` reaches staging on its own; production changes through **Promote to production**.

**A new app starts on a seed image.** Each app type's answers are built, smoke-tested and published on `main` as `ghcr.io/samclement/swhurl-app-template-kotlin:seed-<template commit>-<kind>-<database>-<api>`. A new app's first run's `seed` job copies the one for its own answers and revision to `<app>:0-<sha>`, in seconds, so the platform deploys the app without waiting for its build (about two minutes). The image does not depend on the app's name: the platform gives it its name and description at runtime (`SWHURL_APP`, `SWHURL_DESCRIPTION`), and its API description serves them. The same run's build publishes `1-<sha>`, which the platform deploys next. Template revisions older than 30 days (seeds are deleted then) have no seed: the build is the first image.

## How this repository is laid out

`template/` is a local source tree for the platform's Go renderer (see §37 of
`docs/iteration-2-plan.md` in the pinned platform checkout). Its catalogue (`v2/contract/stacks.json`)
selects the feature answers for Kotlin's two app types, `api` and `worker`. Pass the type, not a
custom combination of answers.

| Answer | What it adds |
| --- | --- |
| `kind` | `web`: an HTTP service on 8080 with `GET /healthz` (`HttpController.kt`). `worker`: no HTTP server; `Worker.kt` does one unit of work every `WORK_INTERVAL_MS` (default a minute); the platform makes it private. |
| `database` | A SQLite database at `DATABASE_PATH` (`Database.kt`, the `sqlite-jdbc` driver), on a volume the platform keeps and backs up nightly, with migrations in `migrations/NNN_name.sql` applied once each at startup |
| `api` | Micronaut OpenAPI writes the API description from the controllers at build time; `src/main/resources/openapi.yaml` is that description, committed (`./gradlew openapi`), served at `/openapi.yaml` and named in `swhurl.yaml` (`provides.api`, `provides.apiFile`), so the platform can show other apps what they can call. A test fails while the file and the routes disagree |

Every app also has `src/main/resources/asyncapi.yaml`, describing the events it publishes ([AsyncAPI 3](https://www.asyncapi.com/docs)) with an example event (`visited` for web, `worked` otherwise), named in `swhurl.yaml` (`provides.eventsFile`): `events.publish()` refuses an event that is not in the file or a payload that does not fit its schema. An app that publishes nothing keeps the file with no channels. Every app also declares the example feature flag `shout`.

Paths are literal. Only `.tmpl` bodies interpret `[[ ]]`; the suffix is removed on output. The root [`template-manifest.json`](template/template-manifest.json) lists files included only for an exact catalogue answer, such as the SQLite migrations. Unlisted files are unconditional. `build.gradle.kts` is literal, so Renovate can update every version in it: it reads the answers from `gradle.properties`, whose `micronautVersion` Renovate updates through a rule in the preset. The Kotlin standard library and `kotlin-reflect` take the Kotlin plugin's version, so one update moves all of Kotlin.

Shared by every Kotlin app and kept at the top level: [`.github/workflows/app.yml`](.github/workflows/app.yml), the checks and image build each app's `container.yml` calls, and [`renovate-preset.json`](renovate-preset.json). The generated caller pins `v0.2.26` by its full commit SHA (`ab963c6a36d1a2ba94e31038fa8955be76c168f3`); this repository's Template workflow calls the local `app.yml` for `api` and `worker`.

## The contract with the platform

[`swhurl.yaml`](template/swhurl.yaml.tmpl) tells the platform what this app is, what its image needs and what it offers, under one comment per kind: its identity (`version`, `stack`, `kind`); its needs (port, health path, user, telemetry, resources and, when used, a database and secret names); its offers (its API and events documents, feature flags). Each field's kind is listed in the platform's [apps guide](https://github.com/samclement/swhurl-platform/blob/main/docs/apps.md#swhurlyaml). What the platform allows the app (its grants: team, who can reach it, the apps it calls, the events it receives, alerts) is never in it: it is set on the platform.

| | Value | Where |
| --- | --- | --- |
| Port (web) | `8080` | `application.properties` |
| Health path (web) | `GET /healthz` returns `{"ok":true}` once the app has started (with a database, after it opened and migrated) | `HttpController.kt` |
| Start-up | a JVM with the agent starts in about 10 s, longer on a busy node; the platform gives every web app up to 120 s before liveness checks begin, and the smoke test waits as long | the platform |
| Resources | at least 100m CPU, 192Mi memory, limit 384Mi (the heap is 70% of the limit): a need, under `resources` | `swhurl.yaml`, `Dockerfile` |
| User | UID 65532, read-only root filesystem friendly (writes only to `/tmp`, and `/data` with a database) | distroless `nonroot` base image |
| OpenTelemetry | the [Java agent](https://opentelemetry.io/docs/zero-code/java/agent/), loaded by the image; traces and JVM metrics over OTLP, logs not exported (stdout is collected) | `build.gradle.kts` (`copyAgent`), `Dockerfile` |
| Logs | JSON on stdout (logback's `JsonEncoder`), with `trace_id` and `span_id` from the agent | `logback.xml` |
| Image | a `jlink` Java 25 runtime with only the modules the app needs, on `distroless/cc`: about 150 MB with the agent, half a stock JRE image | `Dockerfile` |
| Image tags | `<run number>-<short sha>`, never `latest` | the shared `app.yml` |

Every app also gets `Platform.kt`: it tells a web app whether a request comes from another app (a platform-issued token for this app alone), a signed-in person or nobody, and `platform.call("name", "/path")` calls an app this one has been granted a call to on the platform, with this app's token for it ([calling another app](https://github.com/samclement/swhurl-platform/blob/main/docs/apps.md#calling-another-app)). It checks tokens with the JDK's own `java.security`; the only added dependency is the OpenTelemetry API, to name the caller on the span.

`Events.kt` does the same for [events](https://github.com/samclement/swhurl-platform/blob/main/docs/apps.md#events): `events.publish("created", data)` and `events.subscribe("orders.created") { ... }` for the events it publishes (declared in `swhurl.yaml` or `asyncapi.yaml`) and has been granted to receive, over NATS JetStream with the app's own key, as CloudEvents carrying the trace. It adds the `jnats` client.

What the platform injects: `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_PROTOCOL`, `OTEL_SERVICE_NAME` (the app name), and `DATABASE_PATH` with a database. Sign-in happens before requests reach the app; it can read the user from `X-Auth-Request-Email`.

The JVM runs with `-XX:TieredStopAtLevel=1` (only the fast JIT tier: start-up in a fraction of the time, a little less peak speed) and the serial GC. Remove the flag in the `Dockerfile` for a CPU-heavy app.

## Local development

From this repository, with `PLATFORM` pointing to a local platform checkout at
`13339625f878ad3ad060bebca22fb185df502c92`, render to a new output directory. This is a local
render, with no repository creation or seed lookup; running the app locally needs a JDK 25.

```bash
work=$(mktemp -d)
go build -C "$PLATFORM/v2" -o "$work/swhurl-v2" ./cmd/swhurl-v2
"$work/swhurl-v2" app-template render --template template --contract "$PLATFORM/v2/contract/stacks.json" \
  --stack kotlin --type api --app try-it --out "$work/try-it"
cd "$work/try-it"
./gradlew run                           # the agent stays off locally (the image loads it)
curl http://localhost:8080/healthz      # web, from another terminal
./gradlew check                         # compile and tests, as CI does
```

## Checks and dependency updates

The shared `app.yml` checks each PR and requires those checks for every published image: the image build runs `./gradlew check shadowJar copyAgent` once, then a smoke test that starts the image the way the cluster does (read-only root filesystem, `/tmp` and with a database `/data` writable), read from the app's `swhurl.yaml`: a web app must answer its health path within 120 s (the platform's start-up allowance) and then `/`, and every app must stay up. SQLite images must apply migrations, write events, then preserve those rows and write again after a container restart using the same data directory. Only `main` pushes the image.

First builds import the template's shared registry cache, with separate tags for the web/worker, database and API inputs in `gradle.properties`. Events change source but share dependencies. Missing caches fall back to a build, and older kind/database cache tags remain readable while the new tags warm up. The trimmed Java runtime has its own Docker stage, so app source changes do not rebuild `jlink`. Application compilation and tests still run when their inputs change. After a web app answers (or a worker starts), the smoke test checks that its container stays running every second for four seconds; SQLite repeats that check after restart. This catches an early crash immediately but does not cover failures after that observation window; staging health checks remain necessary.

The run that publishes an image builds, tests and smoke-tests it itself, so the tag and the image's `org.opencontainers.image.revision` label name the same commit; a PR image is never republished, and the generated caller grants only `contents: read` and `packages: write`.

The workflow builds `swhurl-v2` from platform commit `13339625f878ad3ad060bebca22fb185df502c92`, using that module's Go version and dependency checksums. Its source and binary stay outside the app's Docker context. For templates, it renders without provenance metadata and uses the same validated catalogue selection for declaration checks and the ordered seed slug (`kind-database-api`). `swhurl-v2 image-declaration --app-dir .` reads `swhurl.yaml` and the documents it names; a refusal stops the build before publication, without a Python fallback. Both CI and the local template check assert the image's version-2 declaration, minimum memory and exact API/events/flags document bytes.

[Renovate](https://docs.renovatebot.com/) opens the update pull requests; each app's `renovate.json` extends this repository's [`renovate-preset.json`](renovate-preset.json): minor, patch and digest updates merge themselves once every check passes, majors wait for you, and Kotlin and Micronaut plugins are grouped. Keep tests for what the app does; an app without them should set `"automerge": false`.

## Verify the template offline

Run `bash check-template.sh` with the pinned local platform checkout (`SWHURL_PLATFORM` overrides
its path), Go 1.26 or newer with the platform modules cached, Git with `clone --revision`, Python 3,
cached `uvx copier@9.18.2`, and local Podman with the Dockerfile's Java 25 and distroless base
images. Gradle needs its wrapper and build dependencies available in the container build or from
their normal repositories.

For `api` and `worker`, this compares the whole generated tree, including executable bits, to Copier
9.18.2 at `12b4daac5176974957af60a86c499a60e2de7ada` (the upstream Copier source with the merged
dependency updates). The parity check asserts and normalizes only the exact caller pin line from
`v0.2.25` to the `v0.2.26` release SHA. It excludes `.copier-answers.yml`, which the renderer
no longer writes. Instead the creator writes just `_commit` (the acquired template's verified full SHA)
and `kind`, `database`, `api` (the selected catalogue answers) after rendering, refusing to overwrite
an existing file. The local check verifies a scratch checkout of the historical pin and writes the
metadata in a separate fixture. Working-tree renders stay metadata-free. The file feeds the existing
seed lookup; it does not enable `copier update` for new Go-rendered apps.

The script also checks names and declarations with the platform CLI, builds both images (running
Gradle `check shadowJar copyAgent` inside each build), compares each image's declaration to the
source, and runs the read-only smoke and SQLite restart checks. It does not publish images.

## Release bootstrap

Before tagging a reusable workflow release, verify every hosted Template job at the exact Kotlin
candidate commit and both published seed images by digest, revision label and declaration. Advance
the generated caller pin only after the workflow release. The workflow release SHA is not the
final template source SHA used for seed lookup. Keep the platform's existing Copier pins until the
hosted `api` and `worker` legs, published seed images and first-run seed lookup are verified for the
final source SHA. Only then repin the platform and switch the console and `app-repo` to the Go
creator. That creator must write the seed metadata successfully before it takes a snapshot or
creates a repository; the renderer itself never looks up a Git revision or writes provenance.
