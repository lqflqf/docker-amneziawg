#!/usr/bin/env bash
# Tests for go-quality.sh in a scratch git repository. A fake engine replaces
# docker, so the tests need no container.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT

mkdir -p "${repo}/.github/hooks" "${repo}/.github/workflows" "${repo}/bin"
cp "${here}/go-quality.sh" "${repo}/.github/hooks/"
hook="${repo}/.github/hooks/go-quality.sh"
printf 'FROM golang:1.0-alpine@sha256:0 AS go-builder\n' >"${repo}/Dockerfile"
printf '    env:\n      GOLANGCI_LINT_VERSION: 9.9.9\n      GOLANGCI_LINT_SHA256: 00\n' \
    >"${repo}/.github/workflows/docker-build.yml"
printf 'package a\n' >"${repo}/a.go"
printf 'module a\n' >"${repo}/go.mod"

# The fake engine writes each call to FAKE_LOG. "run" prints FAKE_OUT and
# exits with FAKE_RC.
cat >"${repo}/bin/engine" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_LOG"
case $1 in
    run) printf '%s' "${FAKE_OUT:-}"; exit "${FAKE_RC:-0}" ;;
esac
EOF
chmod +x "${repo}/bin/engine"
export ENGINE="${repo}/bin/engine" FAKE_LOG="${repo}/engine.log"

cd "$repo"
git init -q
git config user.name test
git config user.email test@example.com
git add -A
git commit -q -m init

fails=0
ok() { echo "ok   - $1"; }
fail() { echo "FAIL - $1: $2"; fails=$((fails + 1)); }

# event <tool> <args json>: a hook event on stdout.
event() { jq -cn --arg t "$1" --argjson a "$2" '{cwd: "'"$repo"'", toolName: $t, toolArgs: $a}'; }
bash_event() { event bash "$(jq -cn --arg c "$1" '{command: $c}')"; }

# run_hook <mode> <stdin>: sets out and rc, and clears the engine log.
run_hook() {
    : >"$FAKE_LOG"
    rc=0
    out=$(bash "$hook" "$1" <<<"$2" 2>/dev/null) || rc=$?
}
runs() { grep -c '^run ' "$FAKE_LOG" || true; }
state="$(git rev-parse --absolute-git-dir)/go-quality-gate.ok"

# expect_gate <name> <command> <runs>: the gate allows the command and calls
# golangci-lint <runs> times.
expect_gate() {
    rm -f "$state"
    FAKE_RC=0 run_hook gate "$(bash_event "$2")"
    if [[ $rc -eq 0 && -z "$out" && "$(runs)" == "$3" ]]; then ok "$1"; else fail "$1" "rc=${rc} runs=$(runs) out=${out}"; fi
}

expect_gate "gate: plain command" "ls -la" 0
expect_gate "gate: git status" "git status --short" 0
expect_gate "gate: git stash push" "git stash push -m x" 0
expect_gate "gate: git commit-tree" "git commit-tree HEAD^{tree}" 0
expect_gate "gate: git commit" "git commit -m x" 1
expect_gate "gate: add, then commit" "git add -A && git commit -m x" 1
expect_gate "gate: global options" "git -C . --no-pager -c a.b=c commit -m x" 1
expect_gate "gate: push in a second line" $'cd sub\ngit push -u origin feature/x' 1
expect_gate "gate: push in a subshell" '(git push)' 1

rm -f "$state"
FAKE_RC=0 run_hook gate "$(bash_event 'git commit -m x')"
FAKE_RC=1 run_hook gate "$(bash_event 'git push')"
if [[ -z "$out" && "$(runs)" == 0 ]]; then ok "gate: no new run after a clean run"; else fail "gate: no new run after a clean run" "runs=$(runs)"; fi

printf 'package a\n\nvar X = 1\n' >a.go
FAKE_RC=1 FAKE_OUT='a.go:3:5: X is unused (unused)' run_hook gate "$(bash_event 'git commit -am x')"
decision=$(jq -r '.permissionDecision' <<<"$out" 2>/dev/null || true)
if [[ $rc -eq 0 && "$decision" == deny && "$out" == *"X is unused"* ]]; then
    ok "gate: a changed file runs again and findings deny"
else
    fail "gate: a changed file runs again and findings deny" "rc=${rc} out=${out}"
fi

FAKE_RC=125 run_hook gate "$(bash_event 'git commit -m x')"
current=$(bash -c 'source "$1"; lint_inputs_hash' _ "$hook")
if [[ $rc -eq 0 && -z "$out" && "$(cat "$state")" != "$current" ]]; then
    ok "gate: a tool failure allows and keeps no hash"
else
    fail "gate: a tool failure allows and keeps no hash" "rc=${rc} out=${out}"
fi

run_hook gate 'git commit, but not JSON'
if [[ $rc -eq 0 && -z "$out" ]]; then ok "gate: bad input allows"; else fail "gate: bad input allows" "rc=${rc} out=${out}"; fi

FAKE_RC=1 FAKE_OUT='a.go:3:5: X is unused (unused)' run_hook verify "$(bash_event 'git commit -am x')"
if [[ $rc -eq 0 && "$(jq -r '.additionalContext' <<<"$out" 2>/dev/null)" == "After this git command"*"X is unused"* ]]; then
    ok "verify: findings after a commit add context"
else
    fail "verify: findings after a commit add context" "rc=${rc} out=${out}"
fi

FAKE_RC=0 run_hook verify "$(bash_event 'git push')"
FAKE_RC=1 run_hook verify "$(bash_event 'git push')"
if [[ -z "$out" && "$(runs)" == 0 ]]; then ok "verify: no new run after a clean run"; else fail "verify: no new run after a clean run" "runs=$(runs)"; fi

run_hook check "$(event edit '{"path": "'"$repo"'/README.md"}')"
if [[ -z "$out" && "$(runs)" == 0 ]]; then ok "check: a file that is not Go"; else fail "check: a file that is not Go" "runs=$(runs)"; fi

FAKE_RC=0 run_hook check "$(event edit '{"path": "'"$repo"'/a.go"}')"
if [[ -z "$out" && "$(runs)" == 1 ]] && grep -q ':ro .* gofmt -e -l -- a.go$' "$FAKE_LOG"; then
    ok "check: a clean Go file"
else
    fail "check: a clean Go file" "out=${out} log=$(cat "$FAKE_LOG")"
fi

FAKE_RC=2 run_hook check "$(event edit '{"path": "'"$repo"'/a.go"}')"
if [[ "$(jq -r '.additionalContext' <<<"$out" 2>/dev/null)" == "gofmt found syntax errors"* ]]; then
    ok "check: a syntax error adds context"
else
    fail "check: a syntax error adds context" "out=${out}"
fi

printf 'package a\n' >b.go
FAKE_RC=0 run_hook stop '{"stopReason": "end_turn"}'
if [[ $rc -eq 0 && -z "$out" ]] && grep -q ' gofmt -s -l -w -- a.go b.go$' "$FAKE_LOG"; then
    ok "stop: formats the changed and new Go files"
else
    fail "stop: formats the changed and new Go files" "out=${out} log=$(cat "$FAKE_LOG")"
fi

git checkout -q a.go
rm b.go
run_hook stop '{}'
if [[ -z "$out" && "$(runs)" == 0 ]]; then ok "stop: no changed Go files"; else fail "stop: no changed Go files" "runs=$(runs)"; fi

if ((fails)); then
    echo "${fails} test(s) failed"
    exit 1
fi
echo "all tests passed"
