# docker-amneziawg — developer instructions

An AmneziaWG VPN server container on Alpine with the Alpine `s6-overlay` package. `awgctl` (Go, static, `/usr/local/bin/awgctl`) holds all config logic. It keeps the configuration in the SQLite database `/config/amneziawg.db`. Commands change only the database. At each start, `awgctl init` renders `/run` from the database. The s6 services read only `/run`.

## Language: ASD-STE100

Write all text (docs, skills, comments, commit messages, PR text) in ASD-STE100 Simplified Technical English:

- One instruction in one sentence. Maximum 20 words in a procedure, 25 words in a description, 6 sentences in a paragraph.
- Use the imperative, the active voice and the simple present tense. Put a condition before its instruction.
- Use simple words with one meaning: "use", not "utilize"; "make sure", not "ensure".
- Do not use a verb "-ing" form as a noun or an adjective. Do not remove articles.
- Write technical names as they are, in backticks. Headings, table cells and list labels can be short phrases.

The `asd-ste100` skill and its `scripts/ste-lint.py` audit text. If the skill and this list do not agree, use this list. Do not add the ASD-STE100 dictionary to the repository (ASD does not let this project copy it).

## Where to find documentation

Each topic has one file. Link to that file. Do not copy its content.

| Topic | File |
|---|---|
| User setup, env vars, `awgctl` usage, troubleshooting, upgrade | `README.md` |
| `awgctl` commands, flags, exit codes | `internal/cli/commands.go` (`groups`), `internal/cli/cli.go` |
| Settings: keys, seed env vars, defaults, rules, `Reissue` | `internal/config/registry.go` |
| AWG generators, rules, version transitions | `internal/awg/` |
| Parameter throughput cost, kernel-module trailer fix | `docs/awg-performance.md` |
| Tunnel MTU | `docs/mtu.md` |
| Vulnerability reports, `/config` trust boundary | `SECURITY.md` |
| Upstream pin updates (rejected proposal) | `docs/design/upstream-pin-updates.md` |
| AWG parameter semantics, CPS tags | `.github/skills/amneziawg-config/references/parameters.md` |
| Standalone AWG confs, host deployment, STE text | `.github/skills/` |
| Copilot CLI hooks (gofmt, golangci-lint) | `.github/hooks/go-quality.sh` |
| Architecture, invariants, CI | this file |

## Build and test

The host needs Docker, not Go. `.github/scripts/go.sh` runs Go in the `golang` image that the Dockerfile pins.

```bash
.github/scripts/go.sh test ./...                    # unit tests
.github/scripts/go.sh vet ./...
bash .github/hooks/go-quality.sh fmt                # gofmt -s on the changed files
GO_CGO=1 .github/scripts/go.sh test -race ./...     # race detector (CI lint job)
docker build -t amneziawg-test .                    # also runs go vet and go test
.github/scripts/integration-test.sh amneziawg-test  # Go integration tests in the image
.github/scripts/smoke-test.sh amneziawg-test        # black box, approximately 1 min, the CI gate
.github/scripts/next-version.test.sh && .github/scripts/release-tags.test.sh
.github/hooks/go-quality.test.sh
```

Set `ENGINE=nerdctl` to use nerdctl. Use only commands and flags that docker and nerdctl both accept. CI runs golangci-lint v2.15.0 with `.golangci.yml` and `--build-tags integration`.

- **Unit tests**: no root and no real binaries. Run external commands through `sys.Runner`. Tests use the fake runner in `internal/sys/systest`. `internal/legacy/legacytest` writes r15 volumes for the `import-legacy` tests. Put each new test in the test file of its package.
- **Integration tests** (`internal/integration`, tag `integration`): run as root in the image with `NET_ADMIN` and `/dev/net/tun`, with the real `awg`, `awg-quick`, `amneziawg-go` and `dnsmasq`. Without `/dev/net/tun`, a local run skips them.
- **Hooks**: the hook in `go-quality.sh` denies `git commit` and `git push` when golangci-lint finds problems. Update `GOLANGCI_LINT_ARM64_SHA256` with the lint version in `docker-build.yml`.

Rules for `smoke-test.sh`:

- Each check must fail by itself. Do not use `test ... && echo`: errexit ignores the left side of `&&`.
- Do not use `cmd | grep -q` (SIGPIPE + pipefail). Use `grep -q ... <<<"$(cmd)"`.
- `nerdctl exec` changes exit codes 2 and 3 to 1. To test an exit code, print `$?` in the container (see `code`).
- Only the end-to-end section gets `/dev/net/tun`. Other checks must accept a tunnel that is up or down.

## Architecture

### Dockerfile (amd64 and arm64)

- The stages are `go-builder` (`amneziawg-go`), `tools-builder` (`awg`, unpatched upstream `awg-quick`), `awgctl-builder` and the runtime.
- `awgctl-builder` runs `go vet` and `go test` before `ARG VERSION`, so a new version does not run them again. `BUILD_DATE` and `VERSION` come after the package layers, for the same reason.
- Digests pin the base images. All stages use one Alpine branch, and the `golang` tag names it (`-alpine3.NN`). Dependabot bumps only the patch and the digest. A person bumps the branch and the `apk` pins in one change.
- Versions pin the `apk` packages. Alpine keeps only the newest version, so bump a pin when the build fails.
- `AMNEZIAWG_*_COMMIT` pins each upstream tag. If a tag moves, the clone fails.
- `abc` is 911:911. `ENTRYPOINT ["/init"]`. `HEALTHCHECK` runs `awgctl health`.
- Do not add `wg`/`wg-quick` aliases, `/etc/wireguard`, `/defaults`, `/app` scripts, `qrencode`, `openresolv` or `coreutils`.

### Go packages (`cmd/awgctl`, `internal/`)

| Package | Role |
|---|---|
| `cli` | Command table, handlers, exit codes, the `change` transaction, `init` |
| `config` | Settings registry (`Key*`), `State`, `Validate`, `Save`, peer operations and name rules |
| `awg` | AWG keys, generators, `Validate`, `Transition`, `Set`, `Regenerate`, `Is3x`/`Has2x` |
| `seed` | First state from the env, public IPv4 detection |
| `store` | SQLite (`modernc.org/sqlite`), embedded `schema.sql`, atomic `Create` |
| `render` | Server `wg0.conf`, peer export, dnsmasq conf, firewall rules |
| `conf` | Conf model, the one writer, the parser |
| `check` | Rules, then the real parsers (`awg setconf`, `dnsmasq --test`) |
| `health` | `awgctl health`. Reads only `/run` and the running system |
| `legacy` | `import-legacy` of the old shell release files |
| `fsafe` | Symlink and owner checks in `/config`, modes, `chown` that does not follow links |
| `keys`, `netcheck` | X25519 keys, PSKs, input checks |
| `sys` | Paths, the `Runner` interface, atomic writes |

### s6-overlay services (`root/etc/s6-overlay/s6-rc.d/`)

```
init-adduser → init-amneziawg-module → init-amneziawg-config → svc-dnsmasq
                                                             → svc-amneziawg
```

- **user bundle**: `root/etc/s6-overlay/user-bundles.d/user/contents.d/` lists the services. s6-overlay 3.2.3.2 and later prints a warning for a bundle in `s6-rc.d/`.
- **init-adduser**: applies `PUID`/`PGID` and refuses `0`. `abc` owns `/config` and runs no process. The banner is 50 columns wide for phone terminals. Keep the right border straight.
- **init-amneziawg-module**: if `ip link add ... type amneziawg` fails, it selects the userspace `amneziawg-go`. It never uses the `wireguard` module or `modprobe`.
- **init-amneziawg-config**: runs `awgctl init`.
- **svc-amneziawg** (oneshot): runs `awg-quick up /run/amneziawg/wg0.conf` with 3 attempts. After the first attempt, it writes `/run/amneziawg-settled`. If dnsmasq already runs, it restarts `svc-dnsmasq`, because `bind-dynamic` can miss the new address. Do not remove this restart.
- **svc-dnsmasq** (longrun): waits a maximum of 60 s for the marker. The marker is not an s6 dependency, because dnsmasq must run when the tunnel fails. If the conf is missing or `dnsmasq --test` fails, it runs `sleep infinity`. Never exec a rejected conf: s6 restarts it in a loop.
- dnsmasq runs as the `dnsmasq` user. `interface=wg0` + `bind-dynamic` limit access to the tunnel. Never change to `listen-address`: it answers on all interfaces.

### `awgctl init` and changes

- `awgctl init` removes the stale `/run` state and runs the `fsafe` checks. If there is no database, it seeds one from the env. If old files exist, it fails with the `import-legacy` hint.
- It loads, checks and renders in one read transaction. Then it logs `Config initialization finished`. The smoke test waits for this line.
- A change is one write transaction: load, change, `--yes` check, `check.Check`, commit. A failure changes nothing. A setting with `Reissue` needs `--yes`. A change that changes nothing saves nothing.
- A peer `id` is 2-254 and the last octet of the peer address. Peer commands take only a plain decimal id. Only peer `<id>` can have the name `peer <id>` (`config.NameFitsID`).

## Invariants

- **The database is the only source of truth.** The seed env vars apply only when there is no database. `PUID` and `PGID` apply at each start.
- **The database holds only configuration.** Do not add counters, timestamps or runtime state.
- **Only a restart applies a change.** `awgctl` commands never change `wg0`, `/run` or a service.
- **The runtime never reads the database.** `awg-quick`, dnsmasq and `awgctl health` read only `/run`.
- **SQLite serializes the writers.** Each change is one `BEGIN IMMEDIATE` transaction. There is no lock file.
- **`journal_mode = DELETE`.** Do not change to WAL: one file must be a full backup.
- **Fatal start errors stop the container** with exit 1 (`/run/s6/basedir/bin/halt`). A failed oneshot alone keeps an idle container that never tries again.
- **Never compare AWG versions to literals** outside `internal/awg`. Use `awg.Is3x` (3.0/3.1) and `awg.Has2x` (2.0/3.x).
- **RandomTrailers ⇒ S1 = S2 = S3 = S4** under 2.0+, and `ContentPaddingAddition = 0`. Generators draw one S value of 12-20.
- **Version changes are deterministic.** `Transition` sets `RandomTrailers` (`on` only for 3.1) and draws S, H, I and the 3.x set again. `Jc`/`Jmin`/`Jmax` and `DisableCookies` stay.
- **Rule violations are errors**, except the S maximums and `S4 > 20` (warnings). amneziawg-go refuses S < 12 under 3.x.
- **H1-H4** (2.0+): ranges that do not overlap. **I1**: a 1200-byte QUIC Initial with one `<r 1178>` tag. Do not split the tag or add a tag-size check.
- **`HeaderProtectionKey`**: a random 32-byte key (`keys.NewSymmetric`), never a clamped X25519 key.
- **I1-I5 only in `[Interface]`**, also in peer confs.
- **Never write an empty value** (`awg` rejects `I2 =`). For the 3.1 switches, only `on` writes a key.
- **Never put an unchecked value in a `PostUp`/`PostDown` line.** bash runs these lines. There are no templates and no custom commands.
- **`/config` is a root-equivalent trust boundary.** `fsafe` refuses symlinks and foreign owners. `ChownTree` never follows a link.
- **Kernel module**: read only major/minor from `/sys/module/amneziawg/version`. Never use the date as a gate.
- **MTU**: `net.mtu` and `net.peer_mtu` default to 1280. Keep `S4 ≤ 20`, so that the default 1420 does not fragment.
- **Port**: the container always listens on 51820. `server.endpoint_port` is only advertised.
- **dnsmasq**: do not add `strict-order`: a dead first upstream adds approximately 2.5 s to each query.

## Development rules

- **New setting**: add a `Key*` constant and a `config.Registry` entry. Use the constant, not the literal key. Put AWG values in `internal/awg`. Write conf output only through `render` and `conf`. Document it in `README.md` and `docker-compose.yml`. Add a unit test.
- **New command**: add one entry to `groups` in `internal/cli/commands.go`. Use `change` for each state change. Keep the exit codes: 0 done, 1 error, 2 usage, 3 refused without `--yes`.
- **Schema change**: edit `internal/store/schema.sql`. There are no migrations, so write the steps in the release notes.
- **Go**: `gofmt`, golangci-lint. Return errors with context. Do not panic. Use `sys.Runner` for each external command.
- **s6 scripts**: start with `#!/usr/bin/with-contenv bash` and `# shellcheck shell=bash`. Put side effects in `main()`. End with `if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi`, not the `&&` form.
- The runtime is busybox plus `bash`, GNU `grep` and the pinned packages.
- Do not recommend `network_mode: host`. The `PostUp` rules then change the host firewall.
- Indentation: 4 spaces for shell, tabs for Go, 2 spaces for Dockerfile/YAML.
- Use conventional commits (`feat:`, `fix:`, `docs:`, `chore:`) and `feature/<name>` branches.

## CI/CD

`docker-build.yml`: `changes` → `version` and `lint` → `smoke` (matrix `docker`, `nerdctl`) → `build` → `release`.

- Only `Dockerfile`, `root/**`, `cmd/**`, `internal/**`, `go.mod`, `go.sum`, `.golangci.yml`, `.dockerignore`, `docker-build.yml` and `.github/scripts/` publish an image. A change to Go tests only runs the tests.
- `lint` runs shellcheck, hadolint, actionlint, the hook tests, golangci-lint and `go test -race`. Each linter has a pinned version and sha256.
- The `master` ruleset requires `smoke (docker)` and `smoke (nerdctl)`. A skipped job does not expand its matrix. Thus `smoke` runs unless a needed job fails, and it skips its steps when `validate` is not `true`.
- On the default branch, the gate compares with the last release tag, so a failed run does not lose a change.
- A release pushes amd64+arm64 to `ghcr.io/lqflqf/amneziawg` as `:<tools>-r<N>`, `:<tools>`, `:latest` and `:sha-<short>`. It also creates the tag `v<tools>-r<N>`.
- Never push `v*-r*` tags manually. They are the build counter (`.github/scripts/next-version.sh`).
- Jobs use `runs-on: ubuntu-24.04`. Change the runner only in a PR of its own.
- The `AMNEZIAWG_{GO,TOOLS}_{VERSION,COMMIT}` `ARG` defaults are the upstream pins. `upstream-check.yml` (daily) opens a PR for a new upstream release. Set `UPSTREAM_PR_TOKEN`, so that this PR starts the normal checks.
