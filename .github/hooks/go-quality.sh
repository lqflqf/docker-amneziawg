#!/usr/bin/env bash
# Copilot CLI hooks that format and lint the Go code. go-quality.json
# connects each mode to a hook event:
#   check  postToolUse (edit, create): tell the model about Go syntax errors.
#          It does not change files.
#   stop   agentStop: run gofmt -s -w on the changed Go files.
#   gate   preToolUse (bash): before git commit and git push, run golangci-lint
#          on the working tree. Deny the command if golangci-lint finds problems.
#   verify postToolUse (bash): after git commit and git push, run golangci-lint
#          again if the working tree changed after the last clean run. Tell
#          the model about the problems.
# To format the changed Go files by hand, run: bash .github/hooks/go-quality.sh fmt
#
# Each hook mode exits 0 on every path, because the CLI denies the tool call
# when a preToolUse hook fails. If a tool is not available, the hook allows the
# call and writes a warning to stderr. CI stays the final check.
# The tools run in the golang image of the Dockerfile. ENGINE=nerdctl runs them
# with nerdctl. The golangci-lint pins come from the lint job in
# .github/workflows/docker-build.yml. Windows is not supported.
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
ENGINE=${ENGINE:-docker}
max_text=4000

# git, then optional global options (-C dir, -c key=value, --no-pager), then
# commit or push as a separate word.
# shellcheck disable=SC2016 # literal backticks
gate_re='(^|[;&|({`[:space:]])git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|--?[A-Za-z][A-Za-z-]*(=[^[:space:]]*)?))*[[:space:]]+(commit|push)([[:space:];&|)`]|$)'

warn() { echo "go-quality: $*" >&2; }

go_image() { sed -n 's/^FROM \(golang:[^ ]*\) AS .*/\1/p' "${root}/Dockerfile" | head -n1; }

# lint_pin <name>: the value of <name> in the env of the CI lint job.
lint_pin() { sed -n "s/^ *$1: *\([^ ]*\) *$/\1/p" "${root}/.github/workflows/docker-build.yml" | head -n1; }

# tool_arg <field>: a field of toolArgs in the hook event on stdin.
tool_arg() {
    jq -r --arg f "$1" '(.toolArgs | if type == "string" then (fromjson? // {}) else . end) | .[$f] // empty' 2>/dev/null
}

# changed_go: the Go files that are different from HEAD, and the new Go files.
changed_go() {
    {
        git -C "$root" diff --name-only --diff-filter=d HEAD -- '*.go' 2>/dev/null ||
            git -C "$root" ls-files -c -- '*.go'
        git -C "$root" ls-files -o --exclude-standard -- '*.go'
    } | sort -u
}

# gofmt_run <mount suffix> <gofmt args...>: run gofmt in the golang image.
# It never pulls the image, so that an edit hook stays fast.
gofmt_run() {
    local mount=$1 image
    shift
    image=$(go_image)
    [[ -n "$image" ]] || return 125
    "$ENGINE" run --rm --pull=never --network none \
        -v "${root}:/src${mount}" -w /src "$image" gofmt "$@"
}

mode_check() {
    local input path cwd out rc files=()
    input=$(cat)
    [[ "$input" == *.go* ]] || return 0
    command -v jq >/dev/null || { warn "jq is missing, so the Go syntax check is off"; return 0; }
    path=$(tool_arg path <<<"$input")
    if [[ -n "$path" ]]; then
        [[ "$path" == *.go ]] || return 0
        if [[ "$path" != /* ]]; then
            cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null)
            path="${cwd:-$PWD}/${path}"
        fi
        [[ "$path" == "$root"/* && -f "$path" ]] || return 0
        files=("${path#"$root"/}")
    else
        # apply_patch and other tools without a path: examine each changed file.
        mapfile -t files < <(changed_go)
    fi
    ((${#files[@]})) || return 0
    out=$(gofmt_run :ro -e -l -- "${files[@]}" 2>&1 >/dev/null)
    rc=$?
    if ((rc != 2)); then
        ((rc == 0)) || warn "gofmt did not run (exit ${rc})"
        return 0
    fi
    jq -n --arg c "gofmt found syntax errors in the Go code:"$'\n'"${out:0:max_text}" \
        '{additionalContext: $c}'
}

do_fmt() {
    local rc files=()
    mapfile -t files < <(changed_go)
    ((${#files[@]})) || return 0
    # -l writes the names of the changed files. stdout of an agentStop hook
    # must stay empty, so they go to stderr.
    gofmt_run "" -s -l -w -- "${files[@]}" >&2
    rc=$?
    # Exit 2: a file has a syntax error. gofmt formats the other files.
    ((rc == 0 || rc == 2)) || warn "gofmt did not run (exit ${rc})"
}

# lint_inputs_hash: a hash of each file that golangci-lint reads, the image and
# the golangci-lint version.
lint_inputs_hash() {
    local f files=()
    while IFS= read -r f; do
        [[ -f "${root}/${f}" ]] && files+=("$f")
    done < <(git -C "$root" ls-files -co --exclude-standard -- '*.go' go.mod go.sum .golangci.yml | sort -u)
    ((${#files[@]})) || return 1
    {
        printf '%s\n' "$(go_image)" "$(lint_pin GOLANGCI_LINT_VERSION)"
        paste -d ' ' <(printf '%s\n' "${files[@]}") \
            <(printf '%s\n' "${files[@]}" | git -C "$root" hash-object --stdin-paths)
    } | sha256sum | cut -d ' ' -f1
}

# run_lint: golangci-lint in the golang image, as in the CI lint job. Exit 1:
# golangci-lint found problems. Other non-zero exits: a tool failure.
run_lint() {
    local image version sha_amd64 sha_arm64
    image=$(go_image)
    version=$(lint_pin GOLANGCI_LINT_VERSION)
    sha_amd64=$(lint_pin GOLANGCI_LINT_SHA256)
    sha_arm64=$(lint_pin GOLANGCI_LINT_ARM64_SHA256)
    [[ -n "$image" && -n "$version" ]] || { echo "the image or golangci-lint pin is missing" >&2; return 125; }
    command -v "$ENGINE" >/dev/null || { echo "${ENGINE} is missing" >&2; return 125; }
    "$ENGINE" image inspect "$image" >/dev/null 2>&1 ||
        "$ENGINE" pull "$image" >/dev/null 2>&1 ||
        { echo "cannot pull ${image}" >&2; return 125; }
    # The volume awgctl-golangci keeps the binary and the golangci-lint cache.
    # Each step exits 125 on failure, so that only golangci-lint can exit 1.
    # shellcheck disable=SC2016 # expanded inside the container
    "$ENGINE" run --rm --pull=never \
        -v "${root}:/src:ro" -w /src \
        -v awgctl-gomod:/go/pkg/mod \
        -v awgctl-gocache:/root/.cache/go-build \
        -v awgctl-golangci:/opt/golangci \
        -e CGO_ENABLED=0 \
        -e GOLANGCI_LINT_CACHE=/opt/golangci/cache \
        -e V="$version" -e SHA_AMD64="$sha_amd64" -e SHA_ARM64="$sha_arm64" \
        "$image" sh -uc '
            case $(uname -m) in
                x86_64) arch=amd64 sha=$SHA_AMD64 ;;
                aarch64) arch=arm64 sha=$SHA_ARM64 ;;
                *) echo "no golangci-lint pin for $(uname -m)" >&2; exit 125 ;;
            esac
            [ -n "$sha" ] || { echo "no golangci-lint sha256 for ${arch}" >&2; exit 125; }
            bin=/opt/golangci/bin/${V}-${arch}/golangci-lint
            if [ ! -x "$bin" ]; then
                name=golangci-lint-${V}-linux-${arch}
                tmp=$(mktemp -d) || exit 125
                wget -q -O "${tmp}/l.tgz" \
                    "https://github.com/golangci/golangci-lint/releases/download/v${V}/${name}.tar.gz" ||
                    { echo "cannot download golangci-lint" >&2; exit 125; }
                echo "${sha}  ${tmp}/l.tgz" | sha256sum -c - >/dev/null ||
                    { echo "golangci-lint sha256 mismatch" >&2; exit 125; }
                tar -xzf "${tmp}/l.tgz" -C "$tmp" "${name}/golangci-lint" || exit 125
                mkdir -p "${bin%/*}" && mv "${tmp}/${name}/golangci-lint" "$bin" || exit 125
                rm -rf "$tmp"
            fi
            "$bin" run --build-tags integration --timeout 8m ./...
            rc=$?
            [ "$rc" -le 1 ] || exit 125
            exit "$rc"
        '
}

# lint_git_command <gate|verify>: read a bash hook event on stdin. If the
# command runs git commit or git push, lint the working tree.
#   gate    preToolUse: deny the command on findings.
#   verify  postToolUse: tell the model about findings. The CLI runs each
#           preToolUse hook of a batch of parallel calls before the first
#           call, so the gate does not see the edits of the same batch.
lint_git_command() {
    local mode=$1 input cmd hash state out rc errors text
    input=$(cat)
    [[ "$input" == *git* ]] || return 0
    command -v jq >/dev/null || { warn "jq is missing, so the lint gate is off"; return 0; }
    cmd=$(tool_arg command <<<"$input")
    [[ "$cmd" =~ $gate_re ]] || return 0

    # The last clean run keeps its hash, so a second git command is free.
    hash=$(lint_inputs_hash) || return 0
    state=$(git -C "$root" rev-parse --path-format=absolute --git-path go-quality-gate.ok 2>/dev/null) || return 0
    [[ "$(cat "$state" 2>/dev/null)" == "$hash" ]] && return 0

    errors=$(mktemp) || return 0
    out=$(run_lint 2>"$errors")
    rc=$?
    case $rc in
        0)
            printf '%s\n' "$hash" >"$state" || true
            ;;
        1)
            ((${#out} <= max_text)) || out="${out:0:max_text}"$'\n'"(The output is cut.)"
            if [[ "$mode" == gate ]]; then
                text="golangci-lint (the CI lint) found problems in the Go code in the working tree, so the go-quality hook stopped this git command. Fix the problems, then run the command again."
            else
                text="After this git command, golangci-lint (the CI lint) found problems in the Go code in the working tree. The commit or push can contain them. Fix the problems, then make a new commit."
            fi
            text+=" To fix gofmt problems, run: bash .github/hooks/go-quality.sh fmt"$'\n\n'"${out}"
            if [[ "$mode" == gate ]]; then
                jq -n --arg r "$text" '{permissionDecision: "deny", permissionDecisionReason: $r}'
            else
                jq -n --arg c "$text" '{additionalContext: $c}'
            fi
            ;;
        *)
            warn "golangci-lint did not run (exit ${rc}). CI stays the final check."
            tail -n 5 "$errors" >&2
            ;;
    esac
    rm -f "$errors"
}

main() {
    case "${1:-}" in
        check) mode_check ;;
        stop)
            cat >/dev/null
            do_fmt
            ;;
        fmt) do_fmt ;;
        gate | verify) lint_git_command "$1" ;;
        *) echo "usage: $0 check|stop|fmt|gate|verify" >&2 ;;
    esac
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
