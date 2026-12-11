#!/usr/bin/env bash
#
# test.sh — every test in this repo, in one command. CI runs exactly this.
#
#   ./test.sh                all suites
#   ./test.sh <step>         one suite: toolchain | coverage | scan | shellcheck | ruff |
#                                       gate | tools | dotaudit | logs | docs | templates
#   ./test.sh -v|--verbose   stream each suite's full output as it runs (the default under CI),
#                            and pass --verbose through to each suite
#   ./test.sh -q|--quiet     a passing suite shows only its last line of output
#   ./test.sh --list         print each suite and what it proves; run nothing
#   ./test.sh -h|--help      this header
#
# A run prints a preamble (project, branch @ commit, mode, tool versions, log dir, the plan), then
# for each suite "[n/N] ▶ name  what it proves", the command, a heartbeat every HEARTBEAT seconds
# (default 10, 0 turns it off) and a result line with the time and the suite's last lines of
# output. A failure shows its last 40 lines, the full log and the command that reruns it. Every
# suite runs even after one fails; a table of all of them and the counts end the run.
# Colour on a terminal or under CI; NO_COLOR=1 turns it off, FORCE_COLOR=1 on.
# Emoji are on; NO_EMOJI=1 turns them off. They sit beside ✓ ✗ ▷ ▶, never instead of them.
#
# Suites:
#   [toolchain]  the tools below are installed, git at 2.54 or newer
#   [coverage]   every tracked shell and Python script is in exactly one lint list, and
#                every scripts/test-* is run by a suite here
#   [scan]       security/gate.sh scan-tree over the working tree
#   [shellcheck] security-relevant shell scripts at default severity, the rest at -S warning
#   [ruff]       ruff check over every Python script
#   gate        scripts/test-security-gate.sh   (the commit/push gate)
#   tools       scripts/test-security-tools.sh  (Claude guard hooks, GitHub sweep, weekly
#                                                audit, dotaudit gate module)
#   dotaudit    scripts/test-dev-audit.sh       (the read-only workspace audit)
#   logs        scripts/test-logs.sh            (decision log and changelog coverage)
#   docs        scripts/test-docs.py            (policy doc links, anchors and index)
#   templates   scripts/test-template-versions.py (template dependency drift, offline)
#
# Requires: git 2.54+, gitleaks, shellcheck, jq, ruff, python3. bash 3.2 compatible.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

PROJECT="devops"
TOOLS="bash git gitleaks shellcheck jq ruff python3"

LIST=0; ONLY=""; VERBOSE="${VERBOSE:-}"; TAIL=3; ARGS="$*"
SUITE_VERBOSE=""   # --verbose, passed through to each suite when asked for on the command line
for arg in "$@"; do
    case "$arg" in
        --list) LIST=1 ;;
        -v|--verbose) VERBOSE=1; SUITE_VERBOSE="--verbose" ;;
        -q|--quiet) VERBOSE=0; TAIL=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        -*) echo "Unknown option: $arg (see ./test.sh --help)"; exit 2 ;;
        *) ONLY="$arg" ;;
    esac
done
# A CI log is read after the run, by someone who was not watching: stream everything there.
if [ -z "$VERBOSE" ]; then
    if [ "${CI:-}" = true ] || [ "${GITHUB_ACTIONS:-}" = true ]; then VERBOSE=1; else VERBOSE=0; fi
fi

# Colour, decided once: off for NO_COLOR, on for FORCE_COLOR or GitHub Actions, else a terminal.
if [ -n "${NO_COLOR:-}" ]; then COLOR=0
elif [ "${FORCE_COLOR:-0}" != 0 ] || [ "${GITHUB_ACTIONS:-}" = true ]; then COLOR=1
elif [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then COLOR=1
else COLOR=0; fi
if [ "$COLOR" -eq 1 ]; then
    BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GREEN=$'\033[32m'
    YELLOW=$'\033[33m'; BLUE=$'\033[34m'; CYAN=$'\033[36m'; RESET=$'\033[0m'
else
    BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; RESET=''
fi
# Emoji, decided once: state only (claude/CLAUDE.md § Progress), next to the symbol, never alone.
if [ -n "${NO_EMOJI:-}" ]; then
    E_SUITE=''; E_RUN=''; E_WAIT=''; E_PASS=''; E_FAIL=''; E_SKIP=''; E_GREEN=''; E_RED=''; E_YELLOW=''
else
    E_SUITE='🧪 '; E_RUN='🔵 '; E_WAIT='⏳ '; E_PASS='✅ '; E_FAIL='❌ '; E_SKIP='⚠️  '
    E_GREEN='🟢 '; E_RED='🔴 '; E_YELLOW='🟡 '
fi
HEARTBEAT="${HEARTBEAT:-10}"
case "$HEARTBEAT" in ''|*[!0-9]*) HEARTBEAT=10 ;; esac

# Parallel indexed arrays (bash 3.2 has no associative arrays).
NAMES=(); RESULTS=(); SECONDS_TAKEN=()
record() { NAMES+=("$1"); RESULTS+=("$2"); SECONDS_TAKEN+=("$3"); }

# What each suite proves, in one line: shown as the suite starts and by --list.
step_what() {
    case "$1" in
        toolchain)  echo "the required tools are installed, git at $GIT_MIN or newer" ;;
        coverage)   echo "every script is in exactly one lint list; every scripts/test-* runs in a suite" ;;
        scan)       echo "the gate finds no secret, personal value or forbidden file in the tree" ;;
        shellcheck) echo "shellcheck is clean: security scripts at default severity, the rest at -S warning" ;;
        ruff)       echo "ruff check is clean over every Python script" ;;
        gate)       echo "the commit/push gate blocks what it must and passes what is clean" ;;
        tools)      echo "the Claude guard hook, the GitHub sweep, the weekly audit, the dotaudit gate module" ;;
        dotaudit)   echo "the read-only workspace audit reports what its fixtures hold" ;;
        logs)       echo "decision log and changelog coverage: whatsup, the hooks, the gate's log rules" ;;
        docs)       echo "policy doc links, anchors and index; workspace CLAUDE.md in sync; mermaid diagrams" ;;
        templates)  echo "template dependency drift, against fixture registries (offline)" ;;
        *)          echo "(no description: add one to step_what)" ;;
    esac
}

# suite() runs twice: PHASE=plan counts the steps for [n/N] and the preamble, then PHASE=run runs
# them (or PHASE=list prints them). wanted <name> <skip reason or "">: true when the step runs now.
PHASE=plan; TOTAL=0; STEP_N=0; PLANNED=""; PLAN_SKIPS=0
wanted() {
    [ -z "$ONLY" ] || [ "$ONLY" = "$1" ] || return 1
    case "$PHASE" in
        plan) TOTAL=$((TOTAL + 1)); PLANNED="$PLANNED $1"
              [ -z "$2" ] || PLAN_SKIPS=$((PLAN_SKIPS + 1)); return 1 ;;
        list) printf '%s%-10s%s %s%s\n' "$BOLD" "$1" "$RESET" "$(step_what "$1")" \
                  "${2:+  ${YELLOW}(skipped: $2)${RESET}}"; return 1 ;;
    esac
    STEP_N=$((STEP_N + 1))
}

info() { printf '   %s%-7s%s %s\n' "$DIM" "$1" "$RESET" "$2"; }

tool_version() {
    [ "$1" = bash ] && { echo "$BASH_VERSION"; return; }
    command -v "$1" > /dev/null 2>&1 || { echo "not installed"; return; }
    "$1" --version 2>&1 | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1
}

# What is about to be tested, and where: enough to tell two runs' logs apart.
preamble() {
    local here t tools="" branch sha dirty
    here="$(pwd -P)"
    # shellcheck disable=SC2088 # a literal ~ for display, not a path to expand
    case "$here" in "$HOME"/*) here="~/${here#"$HOME"/}" ;; esac
    printf '%s%s%s%s  test suite\n' "$BOLD" "$E_SUITE" "$PROJECT" "$RESET"
    if git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
        branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
        sha="$(git rev-parse --short HEAD 2>/dev/null || echo 'no commits')"
        dirty="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
        info repo "$here  ($branch @ $sha, $dirty uncommitted)"
    else
        info repo "$here  (not a git repo)"
    fi
    if [ "$VERBOSE" -eq 1 ]; then info mode "${ARGS:-default} · verbose: streaming every step"
    else info mode "${ARGS:-default} · pass -v to stream every step's output"; fi
    for t in $TOOLS; do tools="$tools${tools:+ · }$t $(tool_version "$t")"; done
    info tools "$tools"
    info logs "$LOG_DIR"
    if [ "$PLAN_SKIPS" -gt 0 ]; then info plan "$TOTAL step(s):$PLANNED  ($PLAN_SKIPS to be skipped)"
    else info plan "$TOTAL step(s):$PLANNED"; fi
}

# run_step <name> <command...>: announces the step, runs it with its output in a log (streamed with
# -v), keeps a heartbeat while it is quiet, and reports the result. Never aborts the script.
run_step() {
    local name="$1"; shift
    wanted "$name" "" || return 0
    local log="$LOG_DIR/$name.log" start rc took last size prev=-1 a cmd=""
    printf '\n%s%s[%s/%s] ▶ %s%s  %s\n' "$BOLD$CYAN" "$E_RUN" "$STEP_N" "$TOTAL" "$name" "$RESET" "$(step_what "$name")"
    if [ "$(type -t "$1")" = function ]; then
        printf '  %sƒ %s  (a function in test.sh)%s\n' "$DIM" "$1" "$RESET"
    else
        for a in "$@"; do case "$a" in *[[:space:]]*) cmd="$cmd '$a'" ;; *) cmd="$cmd $a" ;; esac; done
        printf '  %s$%s%s\n' "$DIM" "$cmd" "$RESET"
    fi
    start=$SECONDS
    : > "$log"
    if [ "$VERBOSE" -eq 1 ]; then
        ( ( "$@" ) 2>&1 | tee "$log" | sed "s/^/    ${DIM}│${RESET} /"; exit "${PIPESTATUS[0]}" ) &
    else
        ( "$@" ) > "$log" 2>&1 &
    fi
    local pid=$! next=$((SECONDS + HEARTBEAT))
    while kill -0 "$pid" 2>/dev/null; do
        sleep 0.2
        if [ "$HEARTBEAT" -gt 0 ] && [ "$SECONDS" -ge "$next" ] && kill -0 "$pid" 2>/dev/null; then
            size="$(wc -c < "$log" | tr -d ' ')"
            # Streamed lines are progress already; the heartbeat speaks when the step is quiet.
            if [ "$VERBOSE" -eq 0 ] || [ "$size" = "$prev" ]; then
                last="$(awk 'NF { l = $0 } END { print l }' "$log" | cut -c1-80)"
                printf '  %s%s… [%s/%s] still running %s (%ss)%s%s\n' "$BLUE" "$E_WAIT" "$STEP_N" "$TOTAL" \
                    "$name" "$((SECONDS - start))" "$RESET" "${last:+  ${DIM}· ${last}${RESET}}"
            fi
            prev="$size"; next=$((SECONDS + HEARTBEAT))
        fi
    done
    wait "$pid"; rc=$?
    took=$((SECONDS - start))
    if [ "$rc" -eq 0 ]; then
        record "$name" PASS "$took"
        printf '  %s%s✓ pass%s  %s%s in %ss%s\n' "$GREEN" "$E_PASS" "$RESET" "$DIM" "$name" "$took" "$RESET"
        # Not streamed: the step's last lines of output, which is what it concluded.
        if [ "$VERBOSE" -eq 0 ]; then
            if [ -s "$log" ]; then
                awk 'NF' "$log" | tail -n "$TAIL" | cut -c1-120 | sed "s/^/    ${DIM}│ /; s/\$/${RESET}/"
            else
                printf '    %s│ (no output)%s\n' "$DIM" "$RESET"
            fi
        fi
    else
        record "$name" FAIL "$took"
        KEEP_LOGS=1
        printf '  %s%s✗ FAIL%s  %s exited %s after %ss; last 40 lines:\n' "$BOLD$RED" "$E_FAIL" "$RESET" "$name" "$rc" "$took"
        tail -n 40 "$log" | sed "s/^/    ${RED}│${RESET} /"
        printf '    %sfull log: %s\n    rerun:    ./test.sh %s%s\n' "$DIM" "$log" "$name" "$RESET"
    fi
}

# skip_step <name> <reason>: the reason names the flag or the tool that would enable the step.
skip_step() {
    wanted "$1" "$2" || return 0
    printf '\n%s%s[%s/%s] ▷ %s%s  %s\n  %sskipped: %s%s\n' "$YELLOW" "$E_SKIP" "$STEP_N" "$TOTAL" "$1" "$RESET" \
        "$(step_what "$1")" "$DIM" "$2" "$RESET"
    record "$1" "SKIP: $2" 0
}

summary() {
    local i=0 failed=0 skipped=0 color mark total reruns=""
    printf '\n%s%-10s %-6s %s%s\n' "$BOLD" STEP TIME RESULT "$RESET"
    while [ "$i" -lt "${#NAMES[@]}" ]; do
        case "${RESULTS[$i]}" in
            PASS) color="$GREEN"; mark="$E_GREEN" ;;
            FAIL) color="$RED"; mark="$E_RED"; failed=$((failed + 1)); reruns="$reruns ./test.sh ${NAMES[$i]};" ;;
            *)    color="$YELLOW"; mark="$E_YELLOW"; skipped=$((skipped + 1)) ;;
        esac
        printf '%-10s %-6s %s%s%s%s\n' "${NAMES[$i]}" "${SECONDS_TAKEN[$i]}s" "$color" "$mark" "${RESULTS[$i]}" "$RESET"
        i=$((i + 1))
    done
    total=$((SECONDS - T0))
    if [ "$failed" -gt 0 ]; then
        printf '\n%s%s✗ %s of %s step(s) failed%s in %ss (%s passed, %s skipped). Logs kept in %s\n' \
            "$BOLD$RED" "$E_RED" "$failed" "${#NAMES[@]}" "$RESET" "$total" \
            "$((${#NAMES[@]} - failed - skipped))" "$skipped" "$LOG_DIR"
        printf '  %srerun:%s%s\n' "$DIM" "${reruns%;}" "$RESET"
        return 1
    fi
    if [ "$skipped" -gt 0 ]; then mark="$E_YELLOW"; else mark="$E_GREEN"; fi
    printf '\n%s%s✓ All checks passed%s  %s%s step(s), %s skipped, in %ss%s\n' \
        "$BOLD$GREEN" "$mark" "$RESET" "$DIM" "${#NAMES[@]}" "$skipped" "$total" "$RESET"
}

# --- step bodies ----------------------------------------------------------------------------------

SHELLCHECK_FILES="
test.sh
security/gate.sh
security/patterns.sh
security/lib/visibility.sh
security/lib/logs.sh
security/lib/loose-files.sh
claude/hooks/guard-git-bypass.sh
claude/hooks/guard-github-write.sh
claude/hooks/session-start.sh
claude/hooks/stop-log-check.sh
claude/hooks/prompt-followup.sh
scripts/dev-audit.sh
scripts/audit/lib.sh
scripts/audit/10-git-hygiene.sh
scripts/audit/20-policy.sh
scripts/audit/30-privacy.sh
scripts/audit/40-disk.sh
scripts/audit/50-gate.sh
scripts/audit/60-launchd.sh
scripts/audit/render-report.sh
scripts/github-security-sweep.sh
scripts/security-audit.sh
scripts/test-security-gate.sh
scripts/test-security-tools.sh
scripts/test-logs.sh
bin/whatsup
bin/doc-dupes
"

# zsh scripts. shellcheck has no zsh support, so these get `zsh -n` instead of a
# lint pass. Keep the two lists disjoint: a file belongs to exactly one.
ZSH_FILES="
"

# Older or less security-relevant shell scripts: shellcheck at -S warning, the floor
# repo-standards.md sets. Style notes (SC2015 `A && B || C` in test assertions) are
# allowed here. A file belongs to exactly one shellcheck list.
SHELLCHECK_WARN_FILES="
bin/vercel-project
scripts/test-dev-audit.sh
"

# Tracked scripts deliberately in no lint list. Reason after the path.
LINT_EXEMPT="
"

# Test scripts that ./test.sh does not run, with the command that does. Not hermetic:
# they read this Mac's live state.
MANUAL_TESTS="
"

REQUIRED_TOOLS="git gitleaks shellcheck jq ruff python3"
GIT_MIN="2.54"

# Python scripts (stdlib only, per scripts/README.md), linted with ruff.
# bin/pwd-gen has no extension; ruff lints a file it is given by name.
PYTHON_FILES="
scripts/audit-dashboard.py
scripts/test-docs.py
scripts/template-versions.py
scripts/test-template-versions.py
"

# version_ge <have> <want> — dotted versions, numeric per field.
# shellcheck disable=SC2329 # called from toolchain_check
version_ge() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)" = "$2" ]
}

# shellcheck disable=SC2329 # invoked through run_step
toolchain_check() {
  local t rc=0 v
  for t in $REQUIRED_TOOLS; do
    if command -v "$t" >/dev/null 2>&1; then echo "  ok    $t"; else echo "  MISSING $t — run ./init.sh"; rc=1; fi
  done
  if command -v git >/dev/null 2>&1; then
    v="$(git --version | awk '{ print $3 }')"
    if version_ge "$v" "$GIT_MIN"; then echo "  ok    git $v (>= $GIT_MIN)"; else echo "  OLD   git $v, need $GIT_MIN+ (brew upgrade git)"; rc=1; fi
  fi
  command -v pre-commit >/dev/null 2>&1 && echo "  ok    pre-commit (optional)" || echo "  skip  pre-commit (optional, not installed)"
  return "$rc"
}

# list_paths <list> — the first field of each non-empty line.
# shellcheck disable=SC2329 # called from coverage_check
list_paths() { printf '%s\n' "$1" | awk 'NF { print $1 }'; }

# script_kind <file> — sh | zsh | py | "" from the extension, then the shebang.
# shellcheck disable=SC2329 # called from coverage_check
script_kind() {
  local f="$1" first kind=""
  case "$f" in *.sh) kind="sh" ;; *.py) kind="py" ;; esac
  first="$(head -n 1 "$f" 2>/dev/null)"
  case "$first" in
    '#!'*python*) kind="py" ;;
    '#!'*zsh*) kind="zsh" ;;
    '#!'*bash*|'#!/bin/sh'*|'#!/usr/bin/env sh'*) kind="sh" ;;
  esac
  printf '%s' "$kind"
}

# shellcheck disable=SC2329,SC2337 # invoked through run_step; runs without pipefail, as it always did
coverage_check() {
  set +o pipefail  # its own subshell: grep -q may close a pipe early
  local f kind n rc=0 lists all_sc exempt manual
  all_sc="$(list_paths "$SHELLCHECK_FILES"; list_paths "$SHELLCHECK_WARN_FILES")"
  exempt="$(list_paths "$LINT_EXEMPT")"
  manual="$(list_paths "$MANUAL_TESTS")"
  # A file in two lists would be linted twice, at two severities.
  for f in $(printf '%s\n' "$all_sc" "$(list_paths "$ZSH_FILES")" "$(list_paths "$PYTHON_FILES")" "$exempt" | sort | uniq -d); do
    echo "  in two lists: $f"; rc=1
  done
  # Every listed file must exist (a rename leaves a dead entry behind).
  for f in $all_sc $(list_paths "$ZSH_FILES") $(list_paths "$PYTHON_FILES") $exempt $manual; do
    [ -f "$f" ] || { echo "  listed but missing: $f"; rc=1; }
  done
  n=0
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    printf '%s\n' "$exempt" | grep -qxF "$f" && continue
    kind="$(script_kind "$f")"
    case "$kind" in
      sh)  lists="$all_sc" ;;
      zsh) lists="$(list_paths "$ZSH_FILES")" ;;
      py)  lists="$(list_paths "$PYTHON_FILES")" ;;
      *)   continue ;;
    esac
    n=$((n + 1))
    printf '%s\n' "$lists" | grep -qxF "$f" || { echo "  not linted ($kind): $f — add it to the $kind list in test.sh, or to LINT_EXEMPT with a reason"; rc=1; }
  done <<EOF
$(git ls-files 2>/dev/null; git ls-files --others --exclude-standard 2>/dev/null)
EOF
  # Every test script runs somewhere.
  for f in scripts/test-*; do
    [ -f "$f" ] || continue
    grep -q "run_suite [a-z-]* *[a-z0-9]* *$f" "$0" && continue
    printf '%s\n' "$manual" | grep -qxF "$f" && continue
    echo "  test never run: $f — add a run_suite line, or list it in MANUAL_TESTS"; rc=1
  done
  [ "$rc" = 0 ] && echo "coverage: every one of $n scripts is linted, every test script runs"
  return "$rc"
}

# shellcheck disable=SC2329 # invoked through run_step
scan_tree() {
  [ -x security/gate.sh ] || { echo "security/gate.sh missing"; return 1; }
  security/gate.sh scan-tree && echo "scan: working tree clean (gate scan-tree)"
}

# shellcheck disable=SC2329 # invoked through run_step
shellcheck_all() {
  command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck is not installed"; return 1; }
  local rc=0
  # shellcheck disable=SC2086 # the lists are deliberately word-split
  shellcheck -x $SHELLCHECK_FILES || rc=1
  # shellcheck disable=SC2086
  shellcheck -x -S warning $SHELLCHECK_WARN_FILES || rc=1
  # shellcheck disable=SC2086
  [ "$rc" = 0 ] && echo "shellcheck: clean ($(echo $SHELLCHECK_FILES | wc -w | tr -d ' ') files at default severity, $(echo $SHELLCHECK_WARN_FILES | wc -w | tr -d ' ') at -S warning)"
  return "$rc"
}

# shellcheck disable=SC2329 # invoked through run_step
zsh_syntax_all() {
  command -v zsh >/dev/null 2>&1 || { echo "zsh is not installed"; return 1; }
  local f rc=0
  for f in $ZSH_FILES; do
    zsh -n "$f" || { echo "zsh -n failed: $f"; rc=1; }
  done
  [ "$rc" = 0 ] && echo "zsh -n: clean ($(echo "$ZSH_FILES" | wc -w | tr -d ' ') files)"
  return "$rc"
}

# shellcheck disable=SC2329 # invoked through run_step
ruff_all() {
  command -v ruff >/dev/null 2>&1 || { echo "ruff is not installed"; return 1; }
  # shellcheck disable=SC2086 # the list is deliberately word-split
  ruff check $PYTHON_FILES && echo "ruff: clean ($(echo $PYTHON_FILES | wc -w | tr -d ' ') files)"
}

# --- the suite ------------------------------------------------------------------------------------

# run_suite <name> <command...>: the name this file has always used for a step. scripts/test-logs.sh
# and coverage_check look for "run_suite <name>" lines here, so the suite keeps the name.
run_suite() { run_step "$@"; }

# The test-* scripts get --verbose only when it was asked for (-v/--verbose), never by CI's default.
# shellcheck disable=SC2086 # $SUITE_VERBOSE is empty or one word: deliberately unquoted
suite() {
    run_suite toolchain toolchain_check
    run_suite coverage coverage_check
    run_suite scan     scan_tree
    run_suite shellcheck shellcheck_all
    run_suite ruff     ruff_all
    run_suite gate     bash scripts/test-security-gate.sh $SUITE_VERBOSE
    run_suite tools    bash scripts/test-security-tools.sh $SUITE_VERBOSE
    run_suite dotaudit bash scripts/test-dev-audit.sh $SUITE_VERBOSE
    run_suite logs     bash scripts/test-logs.sh $SUITE_VERBOSE
    run_suite docs     python3 scripts/test-docs.py $SUITE_VERBOSE
    run_suite templates python3 scripts/test-template-versions.py $SUITE_VERBOSE
}

suite
[ "$TOTAL" -gt 0 ] || { echo "No step named '$ONLY' (see ./test.sh --list)"; exit 2; }
if [ "$LIST" -eq 1 ]; then PHASE=list; suite; exit 0; fi

LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/$PROJECT-test.XXXXXX")"
KEEP_LOGS=0   # a failed step sets this: its full log is worth reading
trap '[ "$KEEP_LOGS" -eq 1 ] || rm -rf "$LOG_DIR"' EXIT
T0=$SECONDS
preamble
PHASE=run; suite
summary
