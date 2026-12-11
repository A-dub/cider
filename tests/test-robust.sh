#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# cider robust test suite
#
# A stricter companion to tests/test.sh. What it does differently:
#
#   • Ownership guard. Every command that can change a note goes through
#     mut(), which refuses to run unless the target note was created by THIS
#     run and is still in the test folder (or a temp folder this run made).
#   • Isolation audit. Every other note in the Notes database is hashed
#     before and after (read-only sqlite); the run fails if any of them
#     changed, appeared or disappeared.
#   • Notes are addressed by id only, and every title carries a unique run
#     id, so duplicate titles and leftovers from old runs are never picked up.
#   • Cleanup runs on any exit and deletes only what this run created.
#   • Every command gets a timeout and /dev/null stdin, so a prompt can't hang.
#   • Strict JSON validation, exact body comparisons, exit-code checks.
#
# Never touched: settings, templates, reminders, messages, sync, export,
# `tags --clean`, and any note this run did not create.
#
# Usage: tests/test-robust.sh [path-to-cider] [options]
#   --only a,b       run only these sections (names below)
#   --keep           leave this run's test notes in place for inspection
#   --native-tags    also test `notes tag` (creates a global hashtag record)
#   --folder NAME    test folder (default "Cider Tests"; must already exist)
#   --tsv FILE       also write results as tab-separated PASS/FAIL/SKIP lines
#   -v               print every command and every passing check
#
# Sections: cli args missing core edit replace replaceall attach pindates
#           checklist table links format tags folders history watch delete
#           edge otherhelp
#
# Requirements: macOS, Full Disk Access for the calling terminal, jq, python3.
# Exit code: 0 all passed, 1 failures, 2 usage/setup error, 3 aborted by guard.
# ─────────────────────────────────────────────────────────────────────────────

set -u
export LC_ALL=en_US.UTF-8

CIDER=""; ONLY=""; KEEP=0; NATIVE_TAGS=0; VERBOSE=0; TSV=""
TEST_FOLDER="Cider Tests"
while [ $# -gt 0 ]; do
    case "$1" in
        --only)        ONLY="${2-}"; shift 2;;
        --keep)        KEEP=1; shift;;
        --native-tags) NATIVE_TAGS=1; shift;;
        --folder)      TEST_FOLDER="${2-}"; shift 2;;
        --tsv)         TSV="${2-}"; shift 2;;
        -v)            VERBOSE=1; shift;;
        -h|--help)     sed -n '2,36p' "$0"; exit 0;;
        -*)            echo "unknown option: $1" >&2; exit 2;;
        *)             CIDER="$1"; shift;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -n "$CIDER" ] || CIDER="$SCRIPT_DIR/../cider"
case "$CIDER" in /*) ;; *) CIDER="$(cd "$(dirname "$CIDER")" 2>/dev/null && pwd)/$(basename "$CIDER")";; esac
[ -x "$CIDER" ] || { echo "FATAL: cider binary not found at $CIDER (run make first)" >&2; exit 2; }
for dep in jq python3 perl; do
    command -v "$dep" >/dev/null 2>&1 || { echo "FATAL: $dep is required" >&2; exit 2; }
done

RUN="r$(date +%m%d%H%M%S)$(( $$ % 100 ))"
PREFIX="CiderTest $RUN"
DB="$HOME/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cider-robust.XXXXXX")"
TIMEOUT=90

PASS=0; FAIL=0; SKIP=0
OWNED=""                 # ids of notes created by this run
ALLOWED_FOLDERS="$TEST_FOLDER"   # newline-separated: folders this run may write in
TMP_FOLDERS=""           # newline-separated: folders this run created
PRE_PKS=""; PRE_OK=0; PRE_MAX=""; SNAP_OK=0
ABORTED=""; WATCH_PID=""; STARTED=0; COMPLETED=0; VERSION_STR="?"
OUT=""; ERR=""; RC=0; LAST=""
: > "$TMP/results"; : > "$TMP/cmdlog"; : > "$TMP/exceptions"

# ── Running cider ────────────────────────────────────────────────────────────

_x() { perl -e 'alarm shift @ARGV; exec { $ARGV[0] } @ARGV or exit 127' "$TIMEOUT" "$@"; }
_post() {
    OUT="$(cat "$TMP/out")"; ERR="$(cat "$TMP/err")"
    [ "$VERBOSE" = 1 ] && printf '    $ %s  → rc=%s\n' "$LAST" "$RC"
    printf '%s\t%s\n' "$RC" "$LAST" >> "$TMP/cmdlog"
    # Objective-C exception text on stderr. One line is known noise and ignored:
    # when a note is deleted, Notes' own search indexer hands Foundation a set
    # where it expects an array, and Foundation logs a warning (not an exception).
    if grep '\*\*\* -\[' "$TMP/err" 2>/dev/null \
        | grep -qv 'NSMutableSet addObjectsFromArray:\]: array argument is not an NSArray'; then
        printf '%s\n' "$LAST" >> "$TMP/exceptions"
    fi
    return 0
}
# run <cider args…>            stdin is /dev/null
run()    { LAST="cider $*"; _x "$CIDER" "$@" >"$TMP/out" 2>"$TMP/err" </dev/null; RC=$?; _post; }
# run_in "<stdin text>" <cider args…>
run_in() { local input="$1"; shift; LAST="cider $* <stdin>"
           printf '%s' "$input" | _x "$CIDER" "$@" >"$TMP/out" 2>"$TMP/err"; RC=${PIPESTATUS[1]}; _post; }

# ── Results ──────────────────────────────────────────────────────────────────

_flat() { printf '%s' "${1-}" | tr '\n\t' '  ' | cut -c1-"${2:-320}"; }
pass() { PASS=$((PASS+1)); printf 'PASS\t%s\n' "$1" >> "$TMP/results"
         [ "$VERBOSE" = 1 ] && printf '  \033[32m✓\033[0m %s\n' "$1"; return 0; }
fail() { FAIL=$((FAIL+1)); printf 'FAIL\t%s\t%s\n' "$1" "$(_flat "${2-}" 420)" >> "$TMP/results"
         printf '  \033[31m✗\033[0m %s\n' "$1"; return 0; }
skip() { SKIP=$((SKIP+1)); printf 'SKIP\t%s\t%s\n' "$1" "$(_flat "${2-}")" >> "$TMP/results"
         printf '  \033[33m–\033[0m %s (skipped: %s)\n' "$1" "${2-}"; return 0; }
ctx()  { printf 'cmd: %s | rc=%s | out: %s | err: %s' "$LAST" "$RC" "$(_flat "$OUT" 150)" "$(_flat "$ERR" 150)"; }
section() { printf '\033[1;34m▶\033[0m %s\n' "$1"; }
want() { [ -z "$ONLY" ] && return 0; case ",$ONLY," in *",$1,"*) return 0;; esac; return 1; }

t_rc()      { if [ "$RC" -eq "$1" ]; then pass "$2"; else fail "$2" "expected exit code $1. $(ctx)"; fi; }
t_fails()   { if [ "$RC" -ne 0 ] && [ "$RC" -lt 128 ]; then pass "$1"; else fail "$1" "expected a non-zero exit code. $(ctx)"; fi; }
t_out()     { case "$OUT" in *"$1"*) pass "$2";; *) fail "$2" "stdout should contain '$1'. $(ctx)";; esac; }
t_err()     { case "$ERR" in *"$1"*) pass "$2";; *) fail "$2" "stderr should contain '$1'. $(ctx)";; esac; }
t_says()    { case "$OUT$ERR" in *"$1"*) pass "$2";; *) fail "$2" "output should mention '$1'. $(ctx)";; esac; }
t_not_out() { case "$OUT" in *"$1"*) fail "$2" "stdout should not contain '$1'. $(ctx)";; *) pass "$2";; esac; }
t_eq()      { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3" "got '$(_flat "$1" 120)', expected '$(_flat "$2" 120)'"; fi; }
t_json()    { if python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$TMP/out" 2>"$TMP/pyerr"
              then pass "$1"; else fail "$1" "not valid JSON ($(tail -1 "$TMP/pyerr" | cut -c1-110)). $(ctx)"; fi; }
# t_jq '<filter>' "name" [jq options such as --arg k v]
t_jq()      { local f="$1" n="$2"; shift 2
              if jq -e "$@" "$f" "$TMP/out" >/dev/null 2>&1; then pass "$n"; else fail "$n" "check failed: $f. $(ctx)"; fi; }

# ── Notes this run owns ──────────────────────────────────────────────────────

folder_pks() { "$CIDER" notes list -f "$1" --json 2>/dev/null </dev/null | jq -r '.[].index' 2>/dev/null | tr '\n' ' '; }
is_owned()   { case " $OWNED " in *" $1 "*) return 0;; esac; return 1; }
in_allowed_folder() {
    local pk="$1" f
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        case " $(folder_pks "$f") " in *" $pk "*) return 0;; esac
    done <<EOF
$ALLOWED_FOLDERS
EOF
    return 1
}
die() { printf '\n\033[31mFATAL: %s\033[0m\n' "$*" >&2; ABORTED="$*"; exit 3; }

# guard <id> — abort the whole run rather than touch a note that isn't ours.
guard() {
    case "${1-}" in ''|*[!0-9]*) die "guard: '${1-}' is not a note id";; esac
    is_owned "$1" || die "guard: note $1 was not created by this run — refusing to touch it"
    [ "$1" -gt "$PRE_MAX" ] || die "guard: note $1 existed before this run — refusing to touch it"
    in_allowed_folder "$1" || die "guard: note $1 is not in a test folder — refusing to touch it"
}
# mut <id> <cider args…>       guarded run of a command that changes note <id>
mut()    { local pk="$1"; shift; guard "$pk"; run "$@"; }
mut_in() { local pk="$1" input="$2"; shift 2; guard "$pk"; run_in "$input" "$@"; }

# new_note VAR "Title suffix" ["body"] — creates "<PREFIX> <suffix>" in the test
# folder, finds the new id by diffing the folder listing, and registers it.
new_note() {
    local __var="$1" __suffix="$2" __title="$PREFIX $2" __before __after __pk __found=""
    eval "$__var=''"
    __before=" $(folder_pks "$TEST_FOLDER") "
    if [ $# -ge 3 ]; then run_in "$__title"$'\n'"$3" notes add --folder "$TEST_FOLDER"
    else run_in "$__title" notes add --folder "$TEST_FOLDER"; fi
    __after="$(folder_pks "$TEST_FOLDER")"
    for __pk in $__after; do
        case "$__before" in *" $__pk "*) ;; *) __found="$__found $__pk";; esac
    done
    # shellcheck disable=SC2086
    set -- $__found
    if [ $# -ne 1 ]; then
        fail "create note '$__suffix'" "could not identify the new note (candidates:'$__found'). $(ctx)"; return 1
    fi
    [ "$1" -gt "$PRE_MAX" ] || die "new_note: id $1 is not newer than the pre-run maximum $PRE_MAX"
    OWNED="$OWNED $1"; eval "$__var=$1"; return 0
}

# body_is <id> "<expected full text>" "name"
body_is() {
    run notes show "$1" --json
    if jq -e --arg b "$2" '.body==$b' "$TMP/out" >/dev/null 2>&1; then pass "$3"
    else fail "$3" "body mismatch. got $(jq -c '.body' "$TMP/out" 2>/dev/null | cut -c1-200) expected $(printf '%s' "$2" | jq -Rsc . | cut -c1-200)"; fi
}
get()       { "$CIDER" notes show "$1" --json 2>/dev/null </dev/null | jq -r "$2" 2>/dev/null; }
att_json()  { "$CIDER" notes attachments "$1" --json 2>/dev/null </dev/null; }
att_count() { att_json "$1" | jq -r 'length' 2>/dev/null; }
# att_spans <id> — the lengths of every text range that carries an attachment
# attribute, e.g. "1" or "1 1". Anything longer than 1 means ordinary text has
# been swallowed into an attachment.
att_spans() { "$CIDER" notes debug "$1" 2>/dev/null </dev/null \
    | awk '/Key: "NSAttachment"/{f=1;next} f&&/Key: /{f=0} f&&/Range: \{/{sub(/.*Range: \{[0-9]+, /,""); sub(/\}.*/,""); printf "%s%s",(n++?" ":""),$0}'; }
moddate()   { "$CIDER" notes getdate "$1" --json 2>/dev/null </dev/null | jq -r '.modified' 2>/dev/null; }
listed()    { jq -e --argjson p "$1" 'any(.[]; .index==$p)' "$TMP/out" >/dev/null 2>&1; }

# ── Isolation audit (read-only, independent of cider) ────────────────────────

cat > "$TMP/snapshot.py" <<'PY'
import sqlite3, sys, hashlib, urllib.parse
db = sys.argv[1]
con = sqlite3.connect("file:" + urllib.parse.quote(db) + "?mode=ro", uri=True, timeout=30)
print("#max\t%d" % con.execute("SELECT max(Z_PK) FROM ZICCLOUDSYNCINGOBJECT").fetchone()[0])
q = """SELECT n.Z_PK, n.ZFOLDER, n.ZMARKEDFORDELETION, n.ZISPINNED, n.ZMODIFICATIONDATE1, n.ZTITLE1, d.ZDATA
       FROM ZICCLOUDSYNCINGOBJECT n LEFT JOIN ZICNOTEDATA d ON d.Z_PK = n.ZNOTEDATA
       WHERE n.ZNOTEDATA IS NOT NULL ORDER BY n.Z_PK"""
for pk, folder, mfd, pinned, mod, title, data in con.execute(q):
    h = hashlib.sha256(repr((folder, mfd, pinned, mod, title)).encode("utf-8"))
    h.update(bytes(data) if data is not None else b"")
    print("%d\t%s" % (pk, h.hexdigest()))
PY
cat > "$TMP/compare.py" <<'PY'
import sys
def load(p):
    d = {}
    for line in open(p, encoding="utf-8").read().splitlines():
        k, v = line.split("\t")
        if not k.startswith("#"): d[k] = v
    return d
before, after, owned = load(sys.argv[1]), load(sys.argv[2]), set(sys.argv[3].split())
changed = sorted(k for k in before if k in after and after[k] != before[k] and k not in owned)
gone    = sorted(k for k in before if k not in after and k not in owned)
new     = sorted(k for k in after if k not in before and k not in owned)
print("%d other notes checked; changed: %s; disappeared: %s; appeared: %s" % (
    len([k for k in before if k not in owned]), changed or "none", gone or "none", new or "none"))
sys.exit(1 if (changed or gone or new) else 0)
PY

# ── Cleanup, audit, report — always run, in this order ───────────────────────

cleanup() {
    section "cleanup"
    if [ "$KEEP" = 1 ]; then echo "  --keep: leaving notes $OWNED in place"; return 0; fi
    local f pk stray="" left="" name
    # Anything that appeared in the test folder during the run is ours to remove,
    # but only when we know for sure what was there before.
    if [ "$PRE_OK" = 1 ] && [ -n "$PRE_MAX" ]; then
        for pk in $(folder_pks "$TEST_FOLDER"); do
            case " $PRE_PKS " in *" $pk "*) continue;; esac
            [ "$pk" -gt "$PRE_MAX" ] || continue
            is_owned "$pk" || { stray="$stray $pk"; OWNED="$OWNED $pk"; }
        done
    fi
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        for pk in $(folder_pks "$f"); do
            is_owned "$pk" || continue
            [ "$pk" -gt "$PRE_MAX" ] || continue
            printf 'y\n' | _x "$CIDER" notes delete "$pk" >/dev/null 2>&1
        done
    done <<EOF
$ALLOWED_FOLDERS
EOF
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        for pk in $(folder_pks "$f"); do is_owned "$pk" && left="$left $pk"; done
    done <<EOF
$ALLOWED_FOLDERS
EOF
    if [ -z "$left" ]; then pass "cleanup: every note this run created is gone"
    else fail "cleanup: every note this run created is gone" "still present:$left"; fi
    if [ -z "$stray" ]; then pass "cleanup: no unexpected extra notes appeared in the test folder"
    else fail "cleanup: no unexpected extra notes appeared in the test folder" "removed strays:$stray"; fi
    left=""
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if "$CIDER" notes folders --json 2>/dev/null </dev/null | jq -e --arg n "$name" 'any(.[]; .name==$n)' >/dev/null 2>&1; then
            _x "$CIDER" notes folder delete "$name" >/dev/null 2>&1 </dev/null
            "$CIDER" notes folders --json 2>/dev/null </dev/null | jq -e --arg n "$name" 'any(.[]; .name==$n)' >/dev/null 2>&1 && left="$left [$name]"
        fi
    done <<EOF
$TMP_FOLDERS
EOF
    if [ -z "$left" ]; then pass "cleanup: temp folders removed"
    else fail "cleanup: temp folders removed" "still present:$left"; fi
}

audit() {
    section "isolation audit"
    local res
    if [ "$SNAP_OK" = 1 ]; then
        if python3 "$TMP/snapshot.py" "$DB" > "$TMP/snap.after" 2>"$TMP/snap.err"; then
            res="$(python3 "$TMP/compare.py" "$TMP/snap.before" "$TMP/snap.after" "$OWNED" 2>&1)"
            if [ $? -eq 0 ]; then pass "isolation: no note outside this run's own notes changed ($res)"
            else fail "isolation: no note outside this run's own notes changed" "$res"; fi
        else fail "isolation: no note outside this run's own notes changed" "could not re-read the database: $(tail -1 "$TMP/snap.err")"; fi
    else skip "isolation: no note outside this run's own notes changed" "database snapshot unavailable"; fi
    if [ -s "$TMP/folders.before" ]; then
        "$CIDER" notes folders --json 2>/dev/null </dev/null | jq -S -c 'sort_by(.name,.parent)' > "$TMP/folders.after" 2>/dev/null
        if [ "$KEEP" = 1 ]; then skip "isolation: folder list is the same as before the run" "--keep"
        elif cmp -s "$TMP/folders.before" "$TMP/folders.after"; then pass "isolation: folder list is the same as before the run"
        else fail "isolation: folder list is the same as before the run" "$(diff "$TMP/folders.before" "$TMP/folders.after" | head -5)"; fi
    fi
    # Nothing should have crashed, hung or logged an Objective-C exception.
    res="$(awk -F'\t' '$1>=128{print "["$2" → "$1"]"}' "$TMP/cmdlog" | sort -u | tr '\n' ' ')"
    if [ -z "$res" ]; then pass "stability: no command crashed or timed out"
    else fail "stability: no command crashed or timed out" "$res"; fi
    res="$(sed -E 's/ [0-9]+( |$)/ N\1/g; s/ <stdin>//' "$TMP/exceptions" | awk '{print $1" "$2" "$3}' | sort -u | tr '\n' ';')"
    if [ -z "$res" ]; then pass "stability: no Objective-C exceptions logged to stderr"
    else fail "stability: no Objective-C exceptions logged to stderr" "seen while running: $res"; fi
}

report() {
    printf '\n══════════════════════════════════════════════════════════════\n'
    printf '  cider robust test report — %s — run %s\n' "$VERSION_STR" "$RUN"
    printf '══════════════════════════════════════════════════════════════\n'
    if [ "$FAIL" -gt 0 ]; then
        printf '\nFAILED (%d):\n' "$FAIL"
        awk -F'\t' '$1=="FAIL"{printf "  ✗ %s\n      %s\n", $2, $3}' "$TMP/results"
    fi
    if [ "$SKIP" -gt 0 ]; then
        printf '\nSKIPPED (%d):\n' "$SKIP"
        awk -F'\t' '$1=="SKIP"{printf "  – %s (%s)\n", $2, $3}' "$TMP/results"
    fi
    printf '\n  passed %d   failed %d   skipped %d\n' "$PASS" "$FAIL" "$SKIP"
    [ -n "$ABORTED" ] && printf '  RUN ABORTED: %s\n' "$ABORTED"
    [ -n "$TSV" ] && cp "$TMP/results" "$TSV" 2>/dev/null
    return 0
}

finish() {
    trap - EXIT INT TERM
    if [ -n "$WATCH_PID" ]; then kill "$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; fi
    if [ "$STARTED" = 1 ] && [ "$COMPLETED" != 1 ] && [ -z "$ABORTED" ]; then
        ABORTED="the script stopped before every section ran (see the error above)"
    fi
    if [ "$STARTED" = 1 ]; then cleanup; audit; fi
    report
    rm -rf "$TMP"
    [ -n "$ABORTED" ] && exit 3
    [ "$FAIL" -eq 0 ] && exit 0
    exit 1
}
trap finish EXIT
trap 'ABORTED="interrupted"; exit 130' INT TERM

# ── Preflight ────────────────────────────────────────────────────────────────

section "preflight"
run --version
[ "$RC" -eq 0 ] || die "cider binary does not run: $(ctx)"
VERSION_STR="$OUT"
run notes folders --json
[ "$RC" -eq 0 ] || die "cannot read the Notes database (Full Disk Access?): $(ctx)"
jq -e --arg f "$TEST_FOLDER" 'any(.[]; .name==$f)' "$TMP/out" >/dev/null 2>&1 \
    || die "test folder \"$TEST_FOLDER\" does not exist — create it in Notes first"
jq -S -c 'sort_by(.name,.parent)' "$TMP/out" > "$TMP/folders.before" 2>/dev/null
run notes list -f "$TEST_FOLDER" --json
if [ "$RC" -eq 0 ] && jq -e 'type=="array"' "$TMP/out" >/dev/null 2>&1; then
    PRE_PKS="$(jq -r '.[].index' "$TMP/out" | tr '\n' ' ')"; PRE_OK=1
else die "cannot list the test folder: $(ctx)"; fi
if python3 "$TMP/snapshot.py" "$DB" > "$TMP/snap.before" 2>"$TMP/snap.err"; then
    SNAP_OK=1; PRE_MAX="$(awk -F'\t' '$1=="#max"{print $2}' "$TMP/snap.before")"
else
    echo "  note: database snapshot unavailable ($(tail -1 "$TMP/snap.err")); falling back to cider's own listing"
    PRE_MAX="$("$CIDER" notes list --json 2>/dev/null </dev/null | jq -r 'map(.index)|max' 2>/dev/null)"
fi
case "$PRE_MAX" in ''|*[!0-9]*) die "could not determine the highest existing note id";; esac
STARTED=1
printf '  %s, folder "%s" (%d existing notes left alone), run id %s\n' \
    "$VERSION_STR" "$TEST_FOLDER" "$(printf '%s' "$PRE_PKS" | wc -w | tr -d ' ')" "$RUN"

# Fixtures
printf 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==' \
    | (base64 -D 2>/dev/null || base64 -d) > "$TMP/pixel.png"
printf 'plain text fixture for %s\n' "$RUN" > "$TMP/fixture $RUN.txt"

# ═════════════════════════════════════════════════════════════════════════════
# Sections
# ═════════════════════════════════════════════════════════════════════════════

s_cli() {
    section "command line surface"
    local g missing comp subs sub
    run --version; t_rc 0 "cli: --version exits 0"
    if printf '%s' "$OUT" | grep -Eq '^cider v[0-9]+\.[0-9]+\.[0-9]+$'; then pass "cli: --version prints 'cider vX.Y.Z'"
    else fail "cli: --version prints 'cider vX.Y.Z'" "$(ctx)"; fi
    run --help; t_rc 0 "cli: --help exits 0"
    missing=""
    for g in notes templates settings rem msg sync; do
        case "$OUT" in *"cider $g"*) ;; *) missing="$missing $g";; esac
    done
    if [ -z "$missing" ]; then pass "cli: --help lists every command group"
    else fail "cli: --help lists every command group" "missing:$missing"; fi
    missing=""
    for g in notes templates settings rem msg sync; do
        run "$g" --help
        if [ "$RC" -ne 0 ] || [ -z "$OUT" ]; then missing="$missing $g(rc=$RC)"; fi
    done
    if [ -z "$missing" ]; then pass "cli: every command group answers --help"
    else fail "cli: every command group answers --help" "no help from:$missing"; fi
    run bogus-command;           t_fails "cli: unknown command exits non-zero"
    run passwords;               t_fails "cli: the removed passwords command is rejected"
    run pw list;                 t_fails "cli: the removed pw alias is rejected"
    run --help;                  t_not_out "password" "cli: --help no longer mentions passwords"
    run notes bogus-subcommand;  t_fails "cli: unknown notes subcommand exits non-zero"
    run --completions list;      t_rc 0 "cli: --completions list exits 0"
    comp="$OUT"; missing=""
    for g in notes templates settings rem msg sync; do
        printf '%s\n' "$comp" | grep -q "^$g:" || missing="$missing $g"
    done
    if [ -z "$missing" ]; then pass "cli: completions cover every command group"
    else fail "cli: completions cover every command group" "missing:$missing"; fi
    run --completions zsh;  t_rc 0 "cli: --completions zsh exits 0";  t_out "#compdef cider" "cli: zsh completion script looks right"
    run --completions bash; t_rc 0 "cli: --completions bash exits 0"; t_out "complete -F _cider cider" "cli: bash completion script looks right"
    run --completions;      t_fails "cli: --completions with no shell exits non-zero"
    run --completions fish; t_fails "cli: --completions with an unknown shell exits non-zero"
    for g in notes msg; do
        subs="$(printf '%s\n' "$comp" | awk -v g="$g:" '$0==g{f=1;next} /^[a-z]+:$/{f=0} f&&NF{print $1}')"
        missing=""
        for sub in $subs; do
            run "$g" "$sub" --help
            if [ "$RC" -ne 0 ] || [ -z "$OUT" ]; then missing="$missing $sub"; fi
        done
        if [ -z "$subs" ]; then fail "cli: every $g subcommand has --help text" "could not read the subcommand list"
        elif [ -z "$missing" ]; then pass "cli: every $g subcommand has --help text"
        else fail "cli: every $g subcommand has --help text" "no help for:$missing"; fi
    done
}

s_args() {
    section "missing arguments"
    local c bad="" X tX
    while IFS= read -r c; do
        [ -n "$c" ] || continue
        # shellcheck disable=SC2086
        run $c
        if [ "$RC" -eq 0 ] || [ "$RC" -ge 128 ]; then bad="$bad [$c → rc=$RC]"; fi
    done <<'EOF'
notes show
notes inspect
notes edit
notes delete
notes move
notes append
notes prepend
notes pin
notes unpin
notes getdate
notes setdate
notes attach
notes detach
notes attachments
notes format
notes check
notes uncheck
notes tag
notes untag
notes link
notes links
notes backlinks
notes history
notes debug
notes checklist
notes table
notes share
notes search
notes export
notes folder
notes folder create
notes folder delete
notes folder rename onlyone
notes folder frobnicate x
notes replace --find x --replace y
notes replace --all --find x
notes replace --all --replace y
templates show
settings get
EOF
    if [ -z "$bad" ]; then pass "args: every command without its required arguments exits non-zero and does not hang"
    else fail "args: every command without its required arguments exits non-zero and does not hang" "$bad"; fi

    tX="$PREFIX Args"
    new_note X "Args" "args body" || return
    bad=""
    mut "$X" notes move "$X";                              [ "$RC" -ne 0 ] || bad="$bad [move N]"
    mut "$X" notes setdate "$X";                           [ "$RC" -ne 0 ] || bad="$bad [setdate N]"
    mut "$X" notes format "$X";                            [ "$RC" -ne 0 ] || bad="$bad [format N]"
    mut "$X" notes format "$X" --bold;                     [ "$RC" -ne 0 ] || bad="$bad [format N --bold]"
    mut "$X" notes tag "$X";                               [ "$RC" -ne 0 ] || bad="$bad [tag N]"
    mut "$X" notes check "$X";                             [ "$RC" -ne 0 ] || bad="$bad [check N]"
    mut "$X" notes attach "$X";                            [ "$RC" -ne 0 ] || bad="$bad [attach N]"
    mut "$X" notes replace "$X" --find a;                  [ "$RC" -ne 0 ] || bad="$bad [replace N --find a]"
    mut "$X" notes append "$X";                            [ "$RC" -ne 0 ] || bad="$bad [append N]"
    mut "$X" notes prepend "$X";                           [ "$RC" -ne 0 ] || bad="$bad [prepend N]"
    mut "$X" notes link "$X";                              [ "$RC" -ne 0 ] || bad="$bad [link N]"
    if [ -z "$bad" ]; then pass "args: a note id without the rest of the arguments exits non-zero"
    else fail "args: a note id without the rest of the arguments exits non-zero" "exit 0 from:$bad"; fi
    body_is "$X" "$tX"$'\n'"args body" "args: incomplete commands leave the note unchanged"
}

s_missing() {
    section "nonexistent note id"
    local NONE=999999937
    run notes show "$NONE"
    case "$OUT$ERR" in *"not found"*) ;; *) skip "missing note: all checks" "note $NONE unexpectedly exists"; return;; esac
    _m() {  # _m "label" <cider args…>
        local label="$1"; shift; run "$@"
        if [ "$RC" -ne 0 ] && [ "$RC" -lt 128 ]; then
            case "$OUT$ERR" in
                *"ot found"*) pass "missing note: $label reports 'not found' and exits non-zero";;
                *) fail "missing note: $label reports 'not found' and exits non-zero" "no 'not found' message. $(ctx)";;
            esac
        else fail "missing note: $label reports 'not found' and exits non-zero" "exit code was $RC. $(ctx)"; fi
    }
    _m "show"        notes show "$NONE"
    _m "show --json" notes show "$NONE" --json
    _m "inspect"     notes inspect "$NONE"
    _m "getdate"     notes getdate "$NONE"
    _m "history"     notes history "$NONE"
    _m "debug"       notes debug "$NONE"
    _m "attachments" notes attachments "$NONE"
    _m "links"       notes links "$NONE"
    _m "backlinks"   notes backlinks "$NONE"
    _m "checklist"   notes checklist "$NONE"
    _m "table"       notes table "$NONE"
    _m "share"       notes share "$NONE"
    _m "edit"        notes edit "$NONE"
    _m "delete"      notes delete "$NONE"
    _m "move"        notes move "$NONE" "$TEST_FOLDER"
    _m "append"      notes append "$NONE" "x"
    _m "prepend"     notes prepend "$NONE" "x"
    _m "replace"     notes replace "$NONE" --find a --replace b
    _m "pin"         notes pin "$NONE"
    _m "unpin"       notes unpin "$NONE"
    _m "setdate"     notes setdate "$NONE" 2024-01-01
    _m "tag"         notes tag "$NONE" "x$RUN"
    _m "untag"       notes untag "$NONE" "x$RUN"
    _m "link"        notes link "$NONE" "x"
    _m "format"      notes format "$NONE" --bold "x"
    _m "check"       notes check "$NONE" 1
    _m "uncheck"     notes uncheck "$NONE" 1
    _m "checklist --add" notes checklist "$NONE" --add "x"
    _m "table --add-row" notes table "$NONE" --add-row "a|b"
    _m "attach"      notes attach "$NONE" "$TMP/pixel.png"
    _m "detach"      notes detach "$NONE" 1
}

s_core() {
    section "create and read"
    local A U L D1 D2 E n0 n1 tA bA fullA uni long pk bad m c
    tA="$PREFIX Alpha"; bA="alpha line one zebra$RUN"$'\n'"alpha line two"; fullA="$tA"$'\n'"$bA"
    new_note A "Alpha" "$bA" || return
    t_out "Created note" "create: reports the new note"
    body_is "$A" "$fullA" "create: text is stored exactly as piped"
    run notes show "$A" --json
    t_json "show: --json is valid JSON"
    t_jq '.index==($pk|tonumber) and .title==$t and .folder==$f and .attachments==0 and (.attachment_names|length)==0' \
        "show: --json has the right id, title, folder and attachment count" --arg pk "$A" --arg t "$tA" --arg f "$TEST_FOLDER"
    run notes show "$A"
    t_rc 0 "show: exits 0"; t_out "alpha line two" "show: prints the body"; t_out "Folder: $TEST_FOLDER" "show: prints the folder"
    run notes "$A"; t_out "alpha line two" "show: bare 'cider notes <N>' works"

    n0="$(folder_pks "$TEST_FOLDER" | wc -w | tr -d ' ')"
    run_in "" notes add --folder "$TEST_FOLDER";            t_out "Aborted" "create: empty input is refused"
    run_in $'  \n\n\t\n' notes add --folder "$TEST_FOLDER"; t_out "Aborted" "create: whitespace-only input is refused"
    n1="$(folder_pks "$TEST_FOLDER" | wc -w | tr -d ' ')"
    t_eq "$n1" "$n0" "create: refused input creates no note"

    uni='Ünïcödé — 日本語 עברית 🍎👩‍👩‍👧‍👦 “curly” "straight" back\slash 100% %s %d %n $HOME `tick`'$'\t''tab'
    if new_note U "Unicode ✓" "$uni"; then
        body_is "$U" "$PREFIX Unicode ✓"$'\n'"$uni" "create: unicode, quotes, backslash, % and tab survive a round trip"
        run notes show "$U" --json; t_json "show: --json is valid JSON for unicode text"
        t_jq '.title==$t' "create: unicode title is kept" --arg t "$PREFIX Unicode ✓"
        run notes show "$U"; t_out '100% %s %d %n $HOME' "show: printf-style sequences print literally"
    fi

    long="$(awk 'BEGIN{for(i=1;i<=2000;i++) printf "line %04d of the long note%s", i, (i<2000?"\n":"")}')"
    if new_note L "Long" "$long"; then
        body_is "$L" "$PREFIX Long"$'\n'"$long" "create: a 2,000-line note round-trips exactly"
        mut "$L" notes append "$L" "tail of long note" -f "$TEST_FOLDER"
        body_is "$L" "$PREFIX Long"$'\n'"$long"$'\n'"tail of long note" "append: works at the end of a large note"
    fi

    new_note D1 "Dup" "first twin"; new_note D2 "Dup" "second twin"
    if [ -n "$D1" ] && [ -n "$D2" ]; then
        if [ "$D1" != "$D2" ]; then pass "create: two notes with the same title get different ids"
        else fail "create: two notes with the same title get different ids" "both $D1"; fi
        mut "$D1" notes append "$D1" "only on first" -f "$TEST_FOLDER"
        body_is "$D1" "$PREFIX Dup"$'\n'"first twin"$'\n'"only on first" "ids: the addressed twin is edited"
        body_is "$D2" "$PREFIX Dup"$'\n'"second twin" "ids: the other same-titled note is untouched"
    fi

    run notes list -f "$TEST_FOLDER" --json
    t_json "list: -f --json is valid JSON"
    t_jq 'all(.[]; has("index") and has("title") and has("folder") and has("attachments") and has("created") and has("modified"))' \
        "list: every entry has id, title, folder, attachments and dates"
    t_jq 'all(.[]; .folder==$f)' "list: -f returns only notes from that folder" --arg f "$TEST_FOLDER"
    bad=""; for pk in $A $U $L $D1 $D2; do listed "$pk" || bad="$bad $pk"; done
    if [ -z "$bad" ]; then pass "list: includes every note just created"; else fail "list: includes every note just created" "missing:$bad"; fi
    c="$(jq -c '[.[].index]|sort' "$TMP/out" 2>/dev/null)"
    run notes list -f "$TEST_FOLDER"
    t_rc 0 "list: text output exits 0"
    if printf '%s\n' "$OUT" | grep -Eq "^ *$A +CiderTest"; then pass "list: text output has a row for the new note"
    else fail "list: text output has a row for the new note" "$(ctx)"; fi
    for m in title modified created; do
        run notes list -f "$TEST_FOLDER" --sort "$m" --json
        t_eq "$(jq -c '[.[].index]|sort' "$TMP/out" 2>/dev/null)" "$c" "list: --sort $m returns the same set of notes"
    done
    run notes list -f "$TEST_FOLDER" --sort modified --json
    t_jq '[.[].modified] as $m | $m == ($m|sort|reverse)' "list: --sort modified is newest first"
    run notes list -f "$TEST_FOLDER" --sort bogus --json
    t_fails "list: an unknown --sort value is rejected"
    run notes list -f "$TEST_FOLDER" --after today --json
    if listed "$A"; then pass "list: --after today includes a note made today"; else fail "list: --after today includes a note made today" "$(ctx)"; fi
    run notes list -f "$TEST_FOLDER" --before 2000-01-01 --json
    t_jq 'length==0' "list: --before 2000-01-01 returns nothing"
    run notes list -f "$TEST_FOLDER" --after not-a-date --json
    t_says "Invalid date" "list: an invalid date is reported"
    t_fails "list: an invalid date exits non-zero"

    run notes inspect "$A" --json
    t_json "inspect: --json is valid JSON"
    t_jq '.id==($pk|tonumber) and .title==$t and .folder==$f and .pinned==false and .characters==($n|tonumber) and .body==$b' \
        "inspect: id, title, folder, character count and body are right" \
        --arg pk "$A" --arg t "$tA" --arg f "$TEST_FOLDER" --arg n "${#fullA}" --arg b "$fullA"
    run notes getdate "$A" --json
    t_json "getdate: --json is valid JSON"
    t_jq '(.created|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")) and (.modified|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")) and (.identifier|test("^[0-9A-Fa-f-]{36}$"))' \
        "getdate: dates are ISO 8601 UTC and the identifier is a UUID"
    run notes folders --json
    t_json "folders: --json is valid JSON"
    t_jq 'any(.[]; .name==$f)' "folders: lists the test folder" --arg f "$TEST_FOLDER"

    run notes search "zebra$RUN" -f "$TEST_FOLDER" --json
    t_json "search: --json is valid JSON"
    t_jq '[.[].index]==[($pk|tonumber)]' "search: a unique body word finds exactly that note" --arg pk "$A"
    run notes search "ZEBRA$RUN" -f "$TEST_FOLDER" --json
    t_jq '[.[].index]==[($pk|tonumber)]' "search: is case-insensitive" --arg pk "$A"
    run notes search "zebra$RUN" -f "$TEST_FOLDER" --title --json
    t_jq 'length==0' "search: --title ignores body text"
    run notes search "zebra$RUN" -f "$TEST_FOLDER" --body --json
    t_jq '[.[].index]==[($pk|tonumber)]' "search: --body finds body text" --arg pk "$A"
    run notes search "$RUN Alpha" -f "$TEST_FOLDER" --title --json
    t_jq '[.[].index]==[($pk|tonumber)]' "search: --title finds a title" --arg pk "$A"
    run notes search 'zebra[a-z]*[0-9]+' -f "$TEST_FOLDER" --regex --json
    t_jq 'any(.[]; .index==($pk|tonumber))' "search: --regex matches" --arg pk "$A"
    run notes search "no-such-text-$RUN-qq" -f "$TEST_FOLDER" --json
    t_json "search: no results is still valid JSON"
    t_jq 'length==0' "search: no results is an empty list"
    run notes search '([' -f "$TEST_FOLDER" --regex
    t_fails "search: an invalid regex exits non-zero"
    run notes search x -f "$TEST_FOLDER" --title --body
    t_fails "search: --title with --body is rejected"

    mut "$A" notes append "$A" "must not land" -f "No Such Folder $RUN"
    t_fails "scope: append -f <other folder> refuses a note from elsewhere"
    body_is "$A" "$fullA" "scope: the refused append changed nothing"
    run notes show "$A" -f "No Such Folder $RUN"
    t_fails "scope: show -f <other folder> does not show a note from elsewhere"
    run notes show "$A" -f "$TEST_FOLDER" --json
    t_jq '.index==($pk|tonumber)' "scope: show -f <its own folder> shows the note" --arg pk "$A"

    for c in attachments checklist table links backlinks history share; do
        run notes "$c" "$A" --json
        t_json "json: '$c --json' on a plain note is valid JSON"
    done
}

s_edit() {
    section "edit, append, prepend"
    local E t t2 b
    t="$PREFIX Edit"
    new_note E "Edit" "orig line 1"$'\n'"orig line 2" || return
    b="$t"$'\n'"new line 1"$'\n'"new line 2"
    mut_in "$E" "$b" notes edit "$E"
    t_rc 0 "edit: piped edit exits 0"; t_out "Note saved" "edit: reports the save"
    body_is "$E" "$b" "edit: piped text replaces the note exactly"
    mut_in "$E" "$b" notes edit "$E"
    t_out "No changes" "edit: identical text is reported as no change"
    mut_in "$E" "" notes edit "$E"
    t_out "Aborted" "edit: empty input is refused"
    body_is "$E" "$b" "edit: refused input leaves the note unchanged"

    mut "$E" notes append "$E" "tail one" -f "$TEST_FOLDER"
    t_rc 0 "append: exits 0"; t_out "Appended" "append: reports success"
    b="$b"$'\n'"tail one";  body_is "$E" "$b" "append: adds the text on a new last line"
    mut "$E" notes append "$E" "-glued" --no-newline -f "$TEST_FOLDER"
    b="$b-glued";           body_is "$E" "$b" "append: --no-newline joins onto the last line"
    mut_in "$E" "piped tail"$'\n' notes append "$E" -f "$TEST_FOLDER"
    b="$b"$'\n'"piped tail"; body_is "$E" "$b" "append: text piped on stdin works (one trailing newline dropped)"
    mut "$E" notes append "$E" two words -f "$TEST_FOLDER"
    b="$b"$'\n'"two words";  body_is "$E" "$b" "append: several arguments are joined with spaces"
    mut "$E" notes append "$E" '50% off: %s %d $x "q" \n' -f "$TEST_FOLDER"
    b="$b"$'\n''50% off: %s %d $x "q" \n'; body_is "$E" "$b" "append: special characters are stored literally"

    mut "$E" notes prepend "$E" "right after title" -f "$TEST_FOLDER"
    t_rc 0 "prepend: exits 0"; t_out "Prepended" "prepend: reports success"
    b="$t"$'\n'"right after title"$'\n'"${b#*$'\n'}"
    body_is "$E" "$b" "prepend: inserts on the line after the title"
    t_eq "$(get "$E" .title)" "$t" "prepend: the title is unchanged"

    t2="$PREFIX Edit Renamed"
    b="$t2"$'\n'"${b#*$'\n'}"
    mut_in "$E" "$b" notes edit "$E"
    t_eq "$(get "$E" .title)" "$t2" "edit: changing the first line changes the title"
    run notes list -f "$TEST_FOLDER" --json
    t_jq 'any(.[]; .index==($pk|tonumber) and .title==$t)' "edit: the list shows the new title" --arg pk "$E" --arg t "$t2"
}

s_replace() {
    section "replace in one note"
    local R t l1 l2 l3 b
    t="$PREFIX Replace"
    l1="The quick brown fox. The QUICK brown dog."; l2="mail alice@example.com and bob@test.org"; l3='cost $5 (50% off) at C:\dir'
    new_note R "Replace" "$l1"$'\n'"$l2"$'\n'"$l3" || return
    mut "$R" notes replace "$R" --find quick --replace slow
    t_rc 0 "replace: exits 0"; t_out "Replaced" "replace: reports success"
    l1="The slow brown fox. The QUICK brown dog."
    body_is "$R" "$t"$'\n'"$l1"$'\n'"$l2"$'\n'"$l3" "replace: is case-sensitive by default"
    mut "$R" notes replace "$R" --find "the " --replace "A " -i
    l1="A slow brown fox. A QUICK brown dog."
    body_is "$R" "$t"$'\n'"$l1"$'\n'"$l2"$'\n'"$l3" "replace: -i replaces every case variant"
    mut "$R" notes replace "$R" --regex --find '([a-z]+)@([a-z.]+)' --replace '$2 at $1'
    l2="mail example.com at alice and test.org at bob"
    body_is "$R" "$t"$'\n'"$l1"$'\n'"$l2"$'\n'"$l3" "replace: --regex supports capture groups"
    mut "$R" notes replace "$R" --find '$5 (50% off)' --replace '€4 [40%]'
    l3='cost €4 [40%] at C:\dir'
    body_is "$R" "$t"$'\n'"$l1"$'\n'"$l2"$'\n'"$l3" "replace: literal mode treats \$ ( ) % as plain text"
    mut "$R" notes replace "$R" --find 'C:\dir' --replace 'D:\new\path'
    l3='cost €4 [40%] at D:\new\path'
    body_is "$R" "$t"$'\n'"$l1"$'\n'"$l2"$'\n'"$l3" "replace: backslashes are literal"
    mut "$R" notes replace "$R" --find " brown" --replace ""
    t_rc 0 "replace: an empty replacement is accepted"
    l1="A slow fox. A QUICK dog."
    b="$t"$'\n'"$l1"$'\n'"$l2"$'\n'"$l3"
    body_is "$R" "$b" "replace: an empty replacement deletes the text"

    mut "$R" notes replace "$R" --find "zzz-not-there-$RUN" --replace x
    t_fails "replace: text that is not there exits non-zero"
    mut "$R" notes replace "$R" --regex --find '([' --replace x
    t_fails "replace: an invalid regex exits non-zero"
    mut "$R" notes replace "$R" --find "" --replace x
    t_fails "replace: an empty search string exits non-zero"
    body_is "$R" "$b" "replace: failed replacements leave the note unchanged"

    mut "$R" notes replace "$R" --find "Replace" --replace "Replaced"
    t_eq "$(get "$R" .title)" "$PREFIX Replaced" "replace: editing the first line updates the title"
}

s_replaceall() {
    section "replace --all (scoped to the test folder)"
    local R1 R2 R3 tok new b1 b2 b3 dry
    tok="ZQ${RUN}ZQ"; new="NEW${RUN}"
    new_note R1 "ReplAll1" "token $tok fox one" || return
    new_note R2 "ReplAll2" "token $tok dog two $tok" || return
    new_note R3 "ReplAll3" "no token here" || return
    b1="$PREFIX ReplAll1"$'\n'"token $tok fox one"; b2="$PREFIX ReplAll2"$'\n'"token $tok dog two $tok"; b3="$PREFIX ReplAll3"$'\n'"no token here"

    run notes replace --all --find "$tok" --replace "$new" --folder "$TEST_FOLDER" --dry-run
    t_rc 0 "replace --all: --dry-run exits 0"
    t_out "Found 3 match(es) in 2 note(s)" "replace --all: --dry-run counts matches and notes"
    t_out "[dry-run]" "replace --all: --dry-run says nothing was changed"
    dry="$OUT"
    body_is "$R1" "$b1" "replace --all: --dry-run changes nothing"
    case "$dry" in *"Found 3 match(es) in 2 note(s)"*) ;; *)
        skip "replace --all: remaining checks" "dry run did not match exactly this run's two notes"; return;; esac

    run notes replace --all --find "$tok" --replace "$new" --folder "$TEST_FOLDER"
    t_out "Cancelled" "replace --all: no answer on stdin cancels"
    run_in "n"$'\n' notes replace --all --find "$tok" --replace "$new" --folder "$TEST_FOLDER"
    t_out "Cancelled" "replace --all: answering n cancels"
    body_is "$R1" "$b1" "replace --all: a cancelled run changes nothing (note 1)"
    body_is "$R2" "$b2" "replace --all: a cancelled run changes nothing (note 2)"

    guard "$R1"; guard "$R2"
    run_in "y"$'\n' notes replace --all --find "$tok" --replace "$new" --folder "$TEST_FOLDER"
    t_rc 0 "replace --all: confirmed run exits 0"
    t_out "Replaced in 2 note(s)" "replace --all: reports how many notes changed"
    body_is "$R1" "$PREFIX ReplAll1"$'\n'"token $new fox one" "replace --all: first matching note updated"
    body_is "$R2" "$PREFIX ReplAll2"$'\n'"token $new dog two $new" "replace --all: every occurrence in the second note updated"
    body_is "$R3" "$b3" "replace --all: a note without the text is untouched"

    run notes replace --all --find "$tok" --replace x --folder "$TEST_FOLDER" --dry-run
    t_out "No matches" "replace --all: reports when nothing matches"
    run notes replace --all --regex --find '([' --replace x --folder "$TEST_FOLDER" --dry-run
    t_fails "replace --all: an invalid regex exits non-zero"
    run notes replace --all --regex -i --find "new${RUN}" --replace x --folder "$TEST_FOLDER" --dry-run
    t_out "in 2 note(s)" "replace --all: --regex -i finds case variants"
}

s_attach() {
    section "attachments"
    local AT AT2 AT3 AT4 AT5 AT6 AT7 t id1 id2 n pos b name
    t="$PREFIX Attach"
    new_note AT "Attach" "BEFORE_MARK middle AFTER_MARK" || return
    mut "$AT" notes attach "$AT" "$TMP/pixel.png"
    t_rc 0 "attach: exits 0"; t_out "inserted" "attach: reports the insertion"
    run notes attachments "$AT" --json
    t_json "attachments: --json is valid JSON"
    t_jq 'length==1 and .[0].index==1 and (.[0].type|test("png"))' "attachments: lists the one PNG"
    id1="$(att_json "$AT" | jq -r '.[0].id')"
    t_eq "$(get "$AT" .attachments)" "1" "attach: show reports one attachment"
    run notes attachments "$AT"; t_rc 0 "attachments: text listing exits 0"

    mut "$AT" notes replace "$AT" --find BEFORE_MARK --replace B4
    mut "$AT" notes replace "$AT" --find AFTER_MARK --replace AF
    t_eq "$(att_count "$AT")" "1" "attach: replacing text around an attachment keeps it"
    t_eq "$(att_json "$AT" | jq -r '.[0].id')" "$id1" "attach: it is still the same attachment"
    run notes show "$AT" --json
    t_jq '.body|startswith($p)' "attach: the attachment stays after the edited text" --arg p "$t"$'\n'"B4 middle AF[📎"

    mut_in "$AT" "$t"$'\n'"rewritten %%ATTACHMENT_0_x%%" notes edit "$AT"
    t_eq "$(att_json "$AT" | jq -r '.[0].id')" "$id1" "attach: a piped edit that rewrites the text before the placeholder keeps the attachment"
    pos=$(( ${#t} + 1 + 10 ))
    t_eq "$(att_json "$AT" | jq -r '.[0].position')" "$pos" "attach: the attachment follows the placeholder to its new position"
    run notes show "$AT" --json
    t_jq '.body == ($t + "\nrewritten [📎 " + .attachment_names[0] + "]")' "attach: the text around the placeholder is right" --arg t "$t"

    mut "$AT" notes replace "$AT" --regex --find '\x{FFFC}' --replace X
    t_fails "attach: a replace that would delete the attachment marker is refused"
    t_eq "$(att_count "$AT")" "1" "attach: the refused replace left the attachment in place"

    pos=$(( ${#t} + 1 ))
    mut "$AT" notes attach "$AT" "$TMP/fixture $RUN.txt" --at "$pos"
    t_rc 0 "attach --at: exits 0"; t_out "position $pos" "attach --at: reports the requested position"
    run notes attachments "$AT" --json
    t_jq 'length==2' "attach --at: the note now has two attachments"
    t_jq '.[0].position==($p|tonumber) and .[1].id==$id' "attach --at: attachments are listed in text order" --arg p "$pos" --arg id "$id1"

    mut "$AT" notes attach "$AT" "$TMP/pixel.png" --at 999999
    t_says "out of range" "attach --at: a position past the end is reported"
    t_fails "attach --at: a position past the end exits non-zero"
    mut "$AT" notes attach "$AT" "$TMP/no-such-file-$RUN.png"
    t_says "not found" "attach: a missing file is reported"
    t_fails "attach: a missing file exits non-zero"
    t_eq "$(att_count "$AT")" "2" "attach: failed attaches add nothing"

    mut "$AT" notes detach "$AT" 9
    t_says "out of range" "detach: an index past the end is reported"
    t_fails "detach: an index past the end exits non-zero"
    mut "$AT" notes detach "$AT" 0
    t_fails "detach: index 0 exits non-zero"
    t_eq "$(att_count "$AT")" "2" "detach: failed detaches remove nothing"
    mut "$AT" notes detach "$AT" 1
    t_out "Removed attachment 1" "detach: reports the removal"
    t_eq "$(att_json "$AT" | jq -r '[.[].id]|join(",")')" "$id1" "detach: removed the first attachment and kept the other"
    mut "$AT" notes detach "$AT" 1
    run notes attachments "$AT" --json
    t_json "attachments: --json is valid JSON when the last attachment is gone"
    t_jq 'length==0' "detach: the note has no attachments left"
    t_eq "$(get "$AT" .attachments)" "0" "detach: show reports zero attachments"

    # One edit that changes text on BOTH sides of an attachment.
    pos=$(( ${#PREFIX} + 8 + 1 + 9 ))
    if new_note AT3 "Attach3" "left side MARK right side"; then
        mut "$AT3" notes attach "$AT3" "$TMP/pixel.png" --at "$pos"
        id1="$(att_json "$AT3" | jq -r '.[0].id')"
        mut_in "$AT3" "$PREFIX Attach3"$'\n'"LEFT side%%ATTACHMENT_0_x%% MARK RIGHT side" notes edit "$AT3"
        t_eq "$(att_json "$AT3" | jq -r '.[0].id')" "$id1" "attach: a piped edit that changes text on both sides of the placeholder keeps the attachment"
        t_eq "$(att_json "$AT3" | jq -r '.[0].type')" "public.png" "attach: after that edit the attachment is still a PNG"
    fi
    if new_note AT4 "Attach4" "left side MARK right side"; then
        mut "$AT4" notes attach "$AT4" "$TMP/pixel.png" --at "$pos"
        id1="$(att_json "$AT4" | jq -r '.[0].id')"
        mut "$AT4" notes replace "$AT4" --regex --find 'left(.*)right' --replace 'LEFT$1RIGHT'
        t_eq "$(att_json "$AT4" | jq -r '.[0].id')" "$id1" "attach: a replace whose match spans the attachment keeps it attached"
    fi

    # Two attachments, text changed in all three places around them, one edit.
    if new_note AT5 "Attach5" "aaa bbb ccc"; then
        pos=$(( ${#PREFIX} + 8 + 1 ))
        mut "$AT5" notes attach "$AT5" "$TMP/pixel.png" --at $(( pos + 3 ))
        mut "$AT5" notes attach "$AT5" "$TMP/fixture $RUN.txt" --at $(( pos + 8 ))
        id1="$(att_json "$AT5" | jq -r '.[0].id')"; id2="$(att_json "$AT5" | jq -r '.[1].id')"
        mut_in "$AT5" "$PREFIX Attach5"$'\n'"AAA%%ATTACHMENT_0_x%% BBB%%ATTACHMENT_1_y%% CCC and more" notes edit "$AT5"
        t_eq "$(att_json "$AT5" | jq -r '[.[].id]|join(",")')" "$id1,$id2" "attach: one edit around two attachments keeps both, in order"
        run notes show "$AT5" --json
        t_jq '.attachments==2 and (.body|startswith($p)) and (.body|endswith(" CCC and more"))' "attach: the text around two attachments is what was piped in" --arg p "$PREFIX Attach5"$'\n'"AAA[📎"
    fi
    # Appending to a note that ends with an attachment.
    if new_note AT6 "Attach6" "ends with a picture"; then
        mut "$AT6" notes attach "$AT6" "$TMP/pixel.png"
        id1="$(att_json "$AT6" | jq -r '.[0].id')"
        mut "$AT6" notes append "$AT6" "line after the picture" -f "$TEST_FOLDER"
        t_eq "$(att_json "$AT6" | jq -r '[.[].id]|join(",")')" "$id1" "attach: appending after a trailing attachment keeps it"
        run notes show "$AT6" --json
        t_jq '.attachments==1 and (.body|endswith("]\nline after the picture"))' "attach: the appended line follows the attachment"
        t_eq "$(att_spans "$AT6")" "1" "attach: only the marker character carries the attachment after an append"
        mut "$AT6" notes prepend "$AT6" "line before" -f "$TEST_FOLDER"
        t_eq "$(att_spans "$AT6")" "1" "attach: still only the marker after a prepend"
    fi
    # A checklist item added to a note that ends with an attachment.
    if new_note AT7 "Attach7" "ends with a picture"; then
        mut "$AT7" notes attach "$AT7" "$TMP/pixel.png"
        id1="$(att_json "$AT7" | jq -r '.[0].id')"
        mut "$AT7" notes checklist "$AT7" --add "item after picture" -f "$TEST_FOLDER"
        t_eq "$(att_json "$AT7" | jq -r '[.[].id]|join(",")')" "$id1" "attach: a checklist item added after a trailing attachment keeps it"
        t_eq "$(att_spans "$AT7")" "1" "attach: only the marker character carries the attachment after a checklist item"
        run notes checklist "$AT7" --json
        t_jq '.total==1 and .items[0].text=="item after picture"' "checklist: an item added after a trailing attachment is a checklist item"
    fi

    if new_note AT2 "Attach2" "text before"; then
        mut "$AT2" notes attach "$AT2" "$TMP/pixel.png"
        mut_in "$AT2" "$PREFIX Attach2"$'\n'"rewritten without a placeholder" notes edit "$AT2"
        t_err "attachment count changed" "attach: a piped edit that drops the placeholder warns on stderr"
    fi
}

s_pindates() {
    section "pin and dates"
    local P m0 c0 want epoch
    new_note P "Pin" "pin body" || return
    mut "$P" notes pin "$P" -f "$TEST_FOLDER"
    t_rc 0 "pin: exits 0"; t_out "Pinned" "pin: reports success"
    run notes list -f "$TEST_FOLDER" --pinned --json
    if listed "$P"; then pass "pin: the note shows up in list --pinned"; else fail "pin: the note shows up in list --pinned" "$(ctx)"; fi
    run notes inspect "$P" --json; t_jq '.pinned==true' "pin: inspect reports pinned"
    mut "$P" notes pin "$P" -f "$TEST_FOLDER";   t_out "already pinned" "pin: pinning twice is reported, not an error"
    mut "$P" notes unpin "$P" -f "$TEST_FOLDER"; t_out "Unpinned" "unpin: reports success"
    run notes list -f "$TEST_FOLDER" --pinned --json
    if listed "$P"; then fail "unpin: the note leaves list --pinned" "$(ctx)"; else pass "unpin: the note leaves list --pinned"; fi
    mut "$P" notes unpin "$P" -f "$TEST_FOLDER"; t_out "not pinned" "unpin: unpinning twice is reported, not an error"

    m0="$(moddate "$P")"; c0="$("$CIDER" notes getdate "$P" --json 2>/dev/null </dev/null | jq -r .created)"
    mut "$P" notes setdate "$P" 2024-01-15T10:30:00 --dry-run -f "$TEST_FOLDER"
    t_rc 0 "setdate: --dry-run exits 0"; t_out "[dry-run]" "setdate: --dry-run says so"
    t_eq "$(moddate "$P")" "$m0" "setdate: --dry-run changes nothing"
    mut "$P" notes setdate "$P" 2024-01-15T10:30:00 -f "$TEST_FOLDER"
    t_rc 0 "setdate: exits 0"; t_out "Updated" "setdate: reports the change"
    epoch="$(date -j -f '%Y-%m-%dT%H:%M:%S' '2024-01-15T10:30:00' +%s 2>/dev/null)"
    want="$(date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
    t_eq "$(moddate "$P")" "$want" "setdate: stores the given local time"
    t_eq "$("$CIDER" notes getdate "$P" --json 2>/dev/null </dev/null | jq -r .created)" "$c0" "setdate: the creation date is untouched"
    run notes list -f "$TEST_FOLDER" --before 2024-02-01 --json
    if listed "$P"; then pass "list: --before includes the back-dated note"; else fail "list: --before includes the back-dated note" "$(ctx)"; fi
    run notes list -f "$TEST_FOLDER" --after 2024-02-01 --json
    if listed "$P"; then fail "list: --after excludes the back-dated note" "$(ctx)"; else pass "list: --after excludes the back-dated note"; fi
    mut "$P" notes setdate "$P" not-a-date -f "$TEST_FOLDER"
    t_fails "setdate: an invalid date exits non-zero"
    t_eq "$(moddate "$P")" "$want" "setdate: an invalid date changes nothing"
    mut "$P" notes setdate "$P" 2024-03-01 -f "$TEST_FOLDER"
    epoch="$(date -j -f '%Y-%m-%dT%H:%M:%S' '2024-03-01T00:00:00' +%s 2>/dev/null)"
    t_eq "$(moddate "$P")" "$(date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" "setdate: a date without a time means local midnight"
    mut "$P" notes append "$P" "edited after back-dating" -f "$TEST_FOLDER"
    if [ "$(moddate "$P")" \> "2024-03-02" ]; then pass "edit: changing a note moves its modified date forward"
    else fail "edit: changing a note moves its modified date forward" "modified is still $(moddate "$P") after an append"; fi
}

s_checklist() {
    section "checklists"
    local C1 C2 t
    t="$PREFIX Checklist"
    if new_note C1 "Checklist" "intro line"; then
        mut "$C1" notes checklist "$C1" --add "first item" -f "$TEST_FOLDER"
        t_out "Added checklist item" "checklist: --add reports success"
        run notes checklist "$C1" --json
        t_json "checklist: --json is valid JSON"
        t_jq '.total==1 and .items[0].text=="first item"' "checklist: the first item added to a note becomes a checklist item"
        body_is "$C1" "$t"$'\n'"intro line"$'\n'"first item"$'\n' "checklist: the first item goes on its own line"
    fi
    new_note C2 "Checklist2" "intro line"$'\n' || return
    mut "$C2" notes checklist "$C2" --add "one" -f "$TEST_FOLDER"
    mut "$C2" notes checklist "$C2" --add "two" -f "$TEST_FOLDER"
    mut "$C2" notes checklist "$C2" --add "three" -f "$TEST_FOLDER"
    run notes checklist "$C2" --json
    t_json "checklist: --json is valid JSON with several items"
    t_jq '.total==3 and .checked==0 and ([.items[].text]==["one","two","three"]) and all(.items[]; .done==false)' \
        "checklist: three added items are listed in order, unchecked"
    mut "$C2" notes check "$C2" 2 -f "$TEST_FOLDER"
    t_rc 0 "check: exits 0"; t_out "Checked item 2" "check: reports the item"
    run notes checklist "$C2" --json
    t_jq '.checked==1 and .items[1].done==true and .items[0].done==false and .items[2].done==false' "check: only that item is checked"
    run notes checklist "$C2" --summary; t_out "1/3" "checklist: --summary counts checked items"
    run notes checklist "$C2"; t_out "[x] two" "checklist: text listing marks the checked item"
    mut "$C2" notes check "$C2" 2 -f "$TEST_FOLDER";   t_out "already checked" "check: checking twice is reported"
    mut "$C2" notes uncheck "$C2" 2 -f "$TEST_FOLDER"; t_out "Unchecked item 2" "uncheck: reports the item"
    run notes checklist "$C2" --json; t_jq '.checked==0' "uncheck: nothing is checked afterwards"
    mut "$C2" notes check "$C2" 9 -f "$TEST_FOLDER"
    t_says "not found" "check: an item number past the end is reported"
    t_fails "check: an item number past the end exits non-zero"
}

s_table() {
    section "tables"
    local T
    new_note T "Table" "table intro" || return
    mut "$T" notes table "$T" --add-row "Name|Value" --add-row "x|1" -f "$TEST_FOLDER"
    t_rc 0 "table: --add-row exits 0"; t_out "Created 2x2 table" "table: creating a table reports its size"
    run notes table "$T" --json
    t_json "table: --json is valid JSON"
    t_jq '. == [{"Name":"x","Value":"1"}]' "table: --json maps headers to values"
    run notes table "$T" --csv;     t_eq "$OUT" "Name,Value"$'\n'"x,1" "table: --csv prints header and rows"
    run notes table "$T" --headers; t_out "Name" "table: --headers prints the header row"
    run notes table "$T" --list;    t_out "1 table(s)" "table: --list counts tables"
    run notes table "$T";           t_out "| x" "table: text output prints the row"
    mut "$T" notes table "$T" --add-row 'a,b|say "hi"' -f "$TEST_FOLDER"
    t_out "Added 1 row(s) to existing table" "table: a row can be added to an existing table"
    mut "$T" notes table "$T" --add-row 'ü|日本' -f "$TEST_FOLDER"
    run notes table "$T" --json
    t_json "table: --json stays valid with quotes, commas and unicode in cells"
    t_jq 'length==3 and .[1]=={"Name":"a,b","Value":"say \"hi\""} and .[2]=={"Name":"ü","Value":"日本"}' "table: added rows keep their cell text"
    run notes table "$T" --csv
    if python3 - "$TMP/out" <<'PY' 2>/dev/null
import csv, sys
rows = list(csv.reader(open(sys.argv[1], encoding="utf-8", newline="")))
sys.exit(0 if rows == [["Name","Value"],["x","1"],["a,b",'say "hi"'],["ü","日本"]] else 1)
PY
    then pass "table: --csv quotes commas and quotes correctly"
    else fail "table: --csv quotes commas and quotes correctly" "$(ctx)"; fi
    t_eq "$(get "$T" .title)" "$PREFIX Table" "table: the note title is unchanged"
}

s_links() {
    section "links"
    local LA LB tA tB
    tA="$PREFIX LinkSource"; tB="$PREFIX LinkTarget"
    new_note LA "LinkSource" "source body" || return
    new_note LB "LinkTarget" "target body" || return
    mut "$LA" notes link "$LA" "$tB" -f "$TEST_FOLDER"
    t_rc 0 "link: exits 0"; t_out "Linked note" "link: reports success"
    run notes links "$LA" --json
    t_json "links: --json is valid JSON"
    t_jq 'length==1 and .[0].targetTitle==$t' "links: lists the one link by target title" --arg t "$tB"
    t_jq '.[0].targetIndex==($pk|tonumber)' "links: targetIndex is the target's note id" --arg pk "$LB"
    run notes backlinks "$LB" --json
    t_json "backlinks: --json is valid JSON"
    t_jq 'any(.[]; .title==$t)' "backlinks: the target lists the linking note" --arg t "$tA"
    t_jq 'any(.[]; .index==($pk|tonumber))' "backlinks: index is the linking note's id" --arg pk "$LA"
    run notes inspect "$LA" --json; t_jq '(.links|length)==1' "inspect: reports the link"
    body_is "$LB" "$tB"$'\n'"target body" "link: the target note's text is not modified"
    mut "$LA" notes link "$LA" "$tA" -f "$TEST_FOLDER"
    t_fails "link: a note cannot link to itself"
    mut "$LA" notes link "$LA" "No Such Note $RUN" -f "$TEST_FOLDER"
    t_fails "link: a missing target exits non-zero"
    run notes links "$LA" --json; t_jq 'length==1' "link: failed links add nothing"
}

s_format() {
    section "format"
    local F b d0 d1 st bad
    b="$PREFIX Format"$'\n'"plain words here"$'\n'"second paragraph line"$'\n'"third line target target"
    new_note F "Format" "${b#*$'\n'}" || return
    run notes debug "$F"; d0="$OUT"
    mut "$F" notes format "$F" --bold -f "$TEST_FOLDER" "words"
    t_rc 0 "format: --bold exits 0"; t_out "Applied bold to 1 occurrence(s)" "format: reports what it applied"
    body_is "$F" "$b" "format: bold does not change the text"
    run notes debug "$F"; d1="$OUT"
    if [ "$d0" != "$d1" ]; then pass "format: bold changes the note's formatting attributes"
    else fail "format: bold changes the note's formatting attributes" "debug output is identical before and after"; fi
    mut "$F" notes format "$F" --bold -f "$TEST_FOLDER" "target"
    t_out "2 occurrence(s)" "format: every occurrence is formatted"
    bad=""
    for st in --italic --bold-italic --underline --strikethrough --mono --body --clear; do
        mut "$F" notes format "$F" "$st" -f "$TEST_FOLDER" "second"
        [ "$RC" -eq 0 ] || bad="$bad $st(rc=$RC)"
    done
    mut "$F" notes format "$F" --heading 1 -f "$TEST_FOLDER" "third"; [ "$RC" -eq 0 ] || bad="$bad --heading1(rc=$RC)"
    mut "$F" notes format "$F" --heading 2 -f "$TEST_FOLDER" "third"; [ "$RC" -eq 0 ] || bad="$bad --heading2(rc=$RC)"
    if [ -z "$bad" ]; then pass "format: every style exits 0"; else fail "format: every style exits 0" "failed:$bad"; fi
    body_is "$F" "$b" "format: no style changes the text"
    mut "$F" notes format "$F" --bold "plain" -f "$TEST_FOLDER"
    t_rc 0 "format: -f after the search text still formats the search text"
    mut "$F" notes format "$F" --bold -f "$TEST_FOLDER" "not-in-note-$RUN"
    t_fails "format: text that is not in the note exits non-zero"
    mut "$F" notes format "$F" --heading 3 -f "$TEST_FOLDER" "third"
    t_fails "format: heading level 3 is rejected"
    body_is "$F" "$b" "format: failed formats leave the text unchanged"
}

s_tags() {
    section "tags"
    local TG t1 t2 t b
    t1="ctag$RUN"; t2="other$RUN"; t="$PREFIX Tags"
    new_note TG "Tags" "body with #$t1 and #$t2 inline" || return
    run notes list -f "$TEST_FOLDER" --tag "$t1" --json
    t_json "tags: list --tag --json is valid JSON"
    t_jq '[.[].index]==[($pk|tonumber)]' "tags: list --tag finds the note with that tag in its text" --arg pk "$TG"
    run notes inspect "$TG" --json
    t_jq 'any(.tags[]; (ascii_downcase|ltrimstr("#"))==$t)' "tags: inspect lists the tag" --arg t "$t1"
    run notes search "$RUN" -f "$TEST_FOLDER" --tag "$t1" --json
    t_jq '[.[].index]==[($pk|tonumber)]' "tags: search --tag narrows results to tagged notes" --arg pk "$TG"
    mut "$TG" notes tag "$TG" "$t2" -f "$TEST_FOLDER"
    t_out "already has tag" "tags: adding a tag the note already has is reported"
    mut "$TG" notes untag "$TG" "$t1" -f "$TEST_FOLDER"
    t_rc 0 "untag: exits 0"; t_out "Removed" "untag: reports success"
    b="$t"$'\n'"body with and #$t2 inline"
    body_is "$TG" "$b" "untag: removes that tag and leaves the other"
    run notes list -f "$TEST_FOLDER" --tag "$t1" --json
    t_jq 'length==0' "untag: the note no longer matches the removed tag"
    mut "$TG" notes untag "$TG" "$t1" -f "$TEST_FOLDER"
    t_out "not found" "untag: removing a tag that is not there is reported"
    if [ "$NATIVE_TAGS" = 1 ]; then
        mut "$TG" notes tag "$TG" "native$RUN" -f "$TEST_FOLDER"
        t_rc 0 "tag: exits 0"; t_out "Added #native$RUN" "tag: reports success"
        run notes list -f "$TEST_FOLDER" --tag "native$RUN" --json
        t_jq '[.[].index]==[($pk|tonumber)]' "tag: list --tag finds the natively tagged note" --arg pk "$TG"
        mut "$TG" notes untag "$TG" "native$RUN" -f "$TEST_FOLDER"
        t_out "Removed" "untag: removes a native tag"
        body_is "$TG" "$b" "untag: the text is back to what it was before the native tag"
    else
        skip "tag: adding a native tag" "creates a hashtag record outside the test notes; run with --native-tags"
    fi
}

s_folders() {
    section "folders and move"
    local M F1 F2 t
    F1="$PREFIX Tmp"; F2="$PREFIX Tmp Renamed"; t="$PREFIX Move"
    TMP_FOLDERS="$TMP_FOLDERS"$'\n'"$F1"$'\n'"$F2"
    ALLOWED_FOLDERS="$ALLOWED_FOLDERS"$'\n'"$F1"$'\n'"$F2"
    run notes folder create "$F1" --parent "$TEST_FOLDER"
    t_rc 0 "folder create: exits 0"; t_out "Created folder" "folder create: reports success"
    run notes folders --json
    t_jq 'any(.[]; .name==$n and .parent==$p)' "folder create: the new folder is listed under its parent" --arg n "$F1" --arg p "$TEST_FOLDER"
    run notes folder create "$F1"; t_out "already exists" "folder create: creating it again is reported"
    new_note M "Move" "move body" || return
    mut "$M" notes move "$M" "$F1"
    t_rc 0 "move: exits 0"; t_out "Moved" "move: reports success"
    t_eq "$(get "$M" .folder)" "$F1" "move: the note is in the new folder"
    run notes list -f "$F1" --json
    t_jq '[.[].index]==[($pk|tonumber)]' "move: the new folder lists exactly that note" --arg pk "$M"
    run notes list -f "$TEST_FOLDER" --json
    if listed "$M"; then fail "move: the old folder no longer lists the note" "$(ctx)"; else pass "move: the old folder no longer lists the note"; fi
    body_is "$M" "$t"$'\n'"move body" "move: the text is unchanged"
    mut "$M" notes move "$M" "$F1"; t_out "already in" "move: moving to the same folder is reported"
    run notes folder delete "$F1"
    t_fails "folder delete: a folder with notes in it is refused"
    run notes folder rename "$F1" "$TEST_FOLDER"
    t_fails "folder rename: renaming onto an existing folder name is refused"
    run notes folder rename "$F1" "$F2"
    t_rc 0 "folder rename: exits 0"; t_out "Renamed folder" "folder rename: reports success"
    t_eq "$(get "$M" .folder)" "$F2" "folder rename: notes inside follow the new name"
    mut "$M" notes move "$M" --folder "$TEST_FOLDER"
    t_eq "$(get "$M" .folder)" "$TEST_FOLDER" "move: --folder form moves the note back"
    run notes folder delete "$F2"
    t_rc 0 "folder delete: an empty folder is deleted"; t_out "Deleted folder" "folder delete: reports success"
    run notes folders --json
    t_jq 'all(.[]; .name!=$a and .name!=$b)' "folder delete: the folder is gone from the list" --arg a "$F1" --arg b "$F2"
    run notes folder delete "No Such Folder $RUN"
    t_fails "folder delete: a missing folder exits non-zero"
}

s_history() {
    section "history"
    local H
    new_note H "History" "v1 line" || return
    run notes history "$H" --json
    t_jq '.edits>=1' "history: a note just created by cider already has an edit recorded"
    mut "$H" notes append "$H" "v2 line" -f "$TEST_FOLDER"
    mut "$H" notes append "$H" "v3 line" -f "$TEST_FOLDER"
    run notes history "$H";         t_rc 0 "history: exits 0"; t_out "History" "history: prints a header"
    run notes history "$H" --json
    t_json "history: --json is valid JSON"
    t_jq '.note==($pk|tonumber)' "history: --json names the note" --arg pk "$H"
    t_jq '.edits>=3' "history: each later change adds to the recorded edits"
    t_jq '(.sessions|length)>=1 and (.sessions[0].start|test("^[0-9]{4}-"))' "history: edits carry a date"
    run notes history "$H" --blame; t_rc 0 "history: --blame exits 0"; t_out "v3 line" "history: --blame shows the current text"
    run notes history "$H" --raw;   t_rc 0 "history: --raw exits 0"
}

s_watch() {
    section "watch"
    local W i seen bad
    perl -e 'alarm 120; exec { $ARGV[0] } @ARGV' "$CIDER" notes watch -f "$TEST_FOLDER" --json --interval 1 \
        >"$TMP/watch.out" 2>"$TMP/watch.err" </dev/null &
    WATCH_PID=$!
    disown "$WATCH_PID" 2>/dev/null
    sleep 3
    if kill -0 "$WATCH_PID" 2>/dev/null; then pass "watch: keeps running until stopped"
    else fail "watch: keeps running until stopped" "exited early: $(head -2 "$TMP/watch.err" | tr '\n' ' ')"; WATCH_PID=""; return; fi
    new_note W "Watch" "watched body"
    seen=0; for i in 1 2 3 4 5 6 7 8 9 10; do
        grep -q "\"event\":\"created\".*$RUN Watch" "$TMP/watch.out" 2>/dev/null && { seen=1; break; }; sleep 1; done
    if [ "$seen" = 1 ]; then pass "watch: reports a note created in the watched folder"
    else fail "watch: reports a note created in the watched folder" "no created event within 10s; output: $(_flat "$(cat "$TMP/watch.out")" 160)"; fi
    if [ -n "$W" ]; then
        mut "$W" notes append "$W" "changed while watched" -f "$TEST_FOLDER"
        seen=0; for i in 1 2 3 4 5 6 7 8 9 10; do
            grep -q "\"event\":\"modified\".*$RUN Watch" "$TMP/watch.out" 2>/dev/null && { seen=1; break; }; sleep 1; done
        if [ "$seen" = 1 ]; then pass "watch: reports a note modified in the watched folder"
        else fail "watch: reports a note modified in the watched folder" "no modified event within 10s; output: $(_flat "$(cat "$TMP/watch.out")" 160)"; fi
    fi
    kill "$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; WATCH_PID=""
    bad="$(python3 - "$TMP/watch.out" <<'PY'
import json, sys
bad = []
for line in open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines():
    if not line.strip(): continue
    try: json.loads(line)
    except Exception: bad.append(line[:60])
print("; ".join(bad[:3]))
PY
)"
    if [ -z "$bad" ]; then pass "watch: with --json every line on stdout is JSON"
    else fail "watch: with --json every line on stdout is JSON" "non-JSON line(s): $bad"; fi
}

s_delete() {
    section "delete"
    local D K
    new_note D "Delete" "to be deleted" || return
    new_note K "Keep" "must survive" || return
    mut "$D" notes delete "$D"
    t_out "Cancelled" "delete: no answer on stdin cancels"
    mut_in "$D" "n"$'\n' notes delete "$D"
    t_out "Cancelled" "delete: answering n cancels"
    run notes show "$D" --json; t_rc 0 "delete: a cancelled delete keeps the note"
    mut_in "$D" "y"$'\n' notes delete "$D"
    t_rc 0 "delete: confirmed delete exits 0"; t_out "Deleted" "delete: reports the deletion"
    run notes show "$D"; t_fails "delete: the note can no longer be shown"
    run notes list -f "$TEST_FOLDER" --json
    if listed "$D"; then fail "delete: the note is gone from the folder list" "$(ctx)"; else pass "delete: the note is gone from the folder list"; fi
    if listed "$K"; then pass "delete: the neighbouring note is still there"; else fail "delete: the neighbouring note is still there" "$(ctx)"; fi
    body_is "$K" "$PREFIX Keep"$'\n'"must survive" "delete: the neighbouring note is unchanged"
    run notes delete "$D"
    t_says "not found" "delete: deleting it again reports 'not found'"
}

s_edge() {
    section "edge cases"
    local CT QT E1 E2 body apples i
    body=$'bell[\a] vt[\v] esc[\033] us[\037] end'
    if new_note CT "Ctrl" "$body"; then
        run notes show "$CT" --json
        t_json "edge: show --json is valid JSON when the text has control characters"
        run notes inspect "$CT" --json
        t_json "edge: inspect --json is valid JSON when the text has control characters"
        run notes show "$CT"; t_rc 0 "edge: plain show still works on that note"
    fi
    if new_note QT 'Q "quoted" back\slash' "plain body"; then
        run notes list -f "$TEST_FOLDER" --json
        t_json "edge: list --json is valid JSON with quotes and a backslash in a title"
        t_jq 'any(.[]; .index==($pk|tonumber) and .title==$t)' "edge: that title round-trips through JSON" \
            --arg pk "$QT" --arg t "$PREFIX Q \"quoted\" back\\slash"
    fi
    apples=""; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do apples="${apples}🍎"; done
    new_note E1 "E $apples" "emoji title one"
    new_note E2 "EE $apples" "emoji title two"
    if [ -n "$E1" ] && [ -n "$E2" ]; then
        run notes list -f "$TEST_FOLDER"
        t_rc 0 "edge: text list exits 0 with long emoji titles"
        if python3 -c 'import sys; open(sys.argv[1],"rb").read().decode("utf-8")' "$TMP/out" 2>/dev/null; then pass "edge: text list is valid UTF-8 when a long emoji title is cut"
        else fail "edge: text list is valid UTF-8 when a long emoji title is cut" "output is not valid UTF-8"; fi
        t_not_out "(null)" "edge: no '(null)' in the list when a long emoji title is cut"
        if printf '%s\n' "$OUT" | grep -Eq "^ *$E1 " && printf '%s\n' "$OUT" | grep -Eq "^ *$E2 "; then pass "edge: both emoji-titled notes have a row"
        else fail "edge: both emoji-titled notes have a row" "$(ctx)"; fi
        run notes search "$RUN E" -f "$TEST_FOLDER"
        t_not_out "(null)" "edge: no '(null)' in search results when a long emoji title is cut"
    fi
}


s_otherhelp() {
    section "reminders, messages, sync (help only — no data read or written)"
    local g
    for g in rem msg sync; do
        run "$g" --help
        t_rc 0 "$g: --help exits 0"
        if [ -n "$OUT" ]; then pass "$g: --help prints usage"; else fail "$g: --help prints usage" "$(ctx)"; fi
    done
    run sync bogus-sub; t_fails "sync: an unknown subcommand exits non-zero"
}

# ═════════════════════════════════════════════════════════════════════════════

want cli        && s_cli
want args       && s_args
want missing    && s_missing
want core       && s_core
want edit       && s_edit
want replace    && s_replace
want replaceall && s_replaceall
want attach     && s_attach
want pindates   && s_pindates
want checklist  && s_checklist
want table      && s_table
want links      && s_links
want format     && s_format
want tags       && s_tags
want folders    && s_folders
want history    && s_history
want watch      && s_watch
want delete     && s_delete
want edge       && s_edge
want otherhelp  && s_otherhelp

COMPLETED=1
exit 0
