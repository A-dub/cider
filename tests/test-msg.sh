#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# cider messages test suite
#
# This suite sends REAL messages. It sends them to exactly one number — the
# one you pass with --to, which should be your own — and nowhere else:
#
#   • CIDER_MSG_ALLOW is set to that number, so the cider binary itself
#     refuses to send to, or change anything in, any other conversation.
#   • Afterwards it checks the message history: nothing may have been sent
#     outside that one conversation, and no conversation may have gone away.
#   • Whole-conversation delete is only ever run up to its confirmation
#     prompt, which is answered "no". Group commands are never run, and a
#     group is only ever named in a --dry-run send.
#   • Contact-name tests use a made-up address book (CIDER_CONTACTS_FILE).
#
# Each effect is verified in the message database, not just by exit code.
# Messages the run sent are deleted from the conversation at the end.
#
# Usage: tests/test-msg.sh [path-to-cider] --to <your own number> [options]
#   --only a,b     run only these sections (names below)
#   --keep         leave this run's test messages in the conversation
#   --tsv FILE     also write results as tab-separated PASS/FAIL/SKIP lines
#   -v             print every command and every passing check
#
# Sections: cli read send contacts attach react edit unsend delete readstate
#           typing helper
#
# Requirements: macOS with Messages signed in, System Integrity Protection off
# (for the helper), Full Disk Access, jq, python3, sqlite3.
# Exit code: 0 all passed, 1 failures, 2 usage/setup error.
# ─────────────────────────────────────────────────────────────────────────────

set -u
export LC_ALL=en_US.UTF-8

CIDER=""; TO_RAW=""; ONLY=""; KEEP=0; VERBOSE=0; TSV=""
while [ $# -gt 0 ]; do
    case "$1" in
        --to)      TO_RAW="${2-}"; shift 2;;
        --only)    ONLY="${2-}"; shift 2;;
        --keep)    KEEP=1; shift;;
        --tsv)     TSV="${2-}"; shift 2;;
        -v)        VERBOSE=1; shift;;
        -h|--help) sed -n '2,33p' "$0"; exit 0;;
        -*)        echo "unknown option: $1" >&2; exit 2;;
        *)         CIDER="$1"; shift;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -n "$CIDER" ] || CIDER="$SCRIPT_DIR/../cider"
case "$CIDER" in /*) ;; *) CIDER="$(cd "$(dirname "$CIDER")" 2>/dev/null && pwd)/$(basename "$CIDER")";; esac
[ -x "$CIDER" ] || { echo "FATAL: cider binary not found at $CIDER (run make first)" >&2; exit 2; }
for dep in jq python3 perl sqlite3; do
    command -v "$dep" >/dev/null 2>&1 || { echo "FATAL: $dep is required" >&2; exit 2; }
done

# The one number this run may message, as Messages writes it (+1XXXXXXXXXX)
DIGITS="$(printf '%s' "$TO_RAW" | tr -cd '0-9')"
case "${#DIGITS}" in
    10) TO="+1$DIGITS";;
    11) TO="+$DIGITS";;
    *)  echo "FATAL: pass your own ten-digit number with --to (this suite sends real messages to it)" >&2; exit 2;;
esac
D10="${TO#+1}"; A="${D10:0:3}"; B="${D10:3:3}"; C4="${D10:6:4}"
OTHER="+15550100199"     # a number that is never messaged; used to prove refusals

export CIDER_MSG_ALLOW="$TO"
unset CIDER_CONTACTS_FILE
if [ -z "${CIDER_MSG_HELPER-}" ] && [ -f "$(dirname "$CIDER")/cider-msg-helper.dylib" ]; then
    export CIDER_MSG_HELPER="$(dirname "$CIDER")/cider-msg-helper.dylib"
fi

RUN="$(date +%m%d%H%M%S)$(( $$ % 100 ))"
TOKEN="ct$RUN"
DB="$HOME/Library/Messages/chat.db"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cider-msg.XXXXXX")"
TIMEOUT=120

PASS=0; FAIL=0; SKIP=0
SENT=""              # ids of messages this run sent
CHAT=""; BASE_ROWID=0; CHATS_BEFORE=0; MSGS_BEFORE=0; STARTED=0; COMPLETED=0; ABORTED=""; VERSION_STR="?"
OUT=""; ERR=""; RC=0; LAST=""; HIDE=0; GUID=""
: > "$TMP/results"; : > "$TMP/cmdlog"

# ── Running cider ────────────────────────────────────────────────────────────

_x() { perl -e 'alarm shift @ARGV; exec { $ARGV[0] } @ARGV or exit 127' "$TIMEOUT" "$@"; }
_post() {
    OUT="$(cat "$TMP/out")"; ERR="$(cat "$TMP/err")"
    [ "$VERBOSE" = 1 ] && printf '    $ %s  → rc=%s\n' "$LAST" "$RC"
    printf '%s\t%s\n' "$RC" "$LAST" >> "$TMP/cmdlog"
    return 0
}
run()     { HIDE=0; LAST="cider $*"; _x "$CIDER" "$@" >"$TMP/out" 2>"$TMP/err" </dev/null; RC=$?; _post; }
# Same, for commands whose output is your own message history: failures show
# the exit code and error text only, never what was printed.
run_private() { run "$@"; HIDE=1; }
run_in()  { local input="$1"; shift; HIDE=0; LAST="cider $* <stdin>"
            printf '%s' "$input" | _x "$CIDER" "$@" >"$TMP/out" 2>"$TMP/err"; RC=${PIPESTATUS[1]}; _post; }
sql()     { sqlite3 -readonly "$DB" "$1" 2>/dev/null; }

# ── Results ──────────────────────────────────────────────────────────────────

_flat() { printf '%s' "${1-}" | tr '\n\t' '  ' | cut -c1-"${2:-320}"; }
pass() { PASS=$((PASS+1)); printf 'PASS\t%s\n' "$1" >> "$TMP/results"
         [ "$VERBOSE" = 1 ] && printf '  \033[32m✓\033[0m %s\n' "$1"; return 0; }
fail() { FAIL=$((FAIL+1)); printf 'FAIL\t%s\t%s\n' "$1" "$(_flat "${2-}" 420)" >> "$TMP/results"
         printf '  \033[31m✗\033[0m %s\n' "$1"; return 0; }
skip() { SKIP=$((SKIP+1)); printf 'SKIP\t%s\t%s\n' "$1" "$(_flat "${2-}")" >> "$TMP/results"
         printf '  \033[33m–\033[0m %s (skipped: %s)\n' "$1" "${2-}"; return 0; }
ctx()  { if [ "$HIDE" = 1 ]; then printf 'cmd: %s | rc=%s | out: (hidden) | err: %s' "$LAST" "$RC" "$(_flat "$ERR" 150)"
         else printf 'cmd: %s | rc=%s | out: %s | err: %s' "$LAST" "$RC" "$(_flat "$OUT" 150)" "$(_flat "$ERR" 150)"; fi; }
section() { printf '\033[1;34m▶\033[0m %s\n' "$1"; }
want() { [ -z "$ONLY" ] && return 0; case ",$ONLY," in *",$1,"*) return 0;; esac; return 1; }

t_rc()      { if [ "$RC" -eq "$1" ]; then pass "$2"; else fail "$2" "expected exit code $1. $(ctx)"; fi; }
t_fails()   { if [ "$RC" -ne 0 ] && [ "$RC" -lt 128 ]; then pass "$1"; else fail "$1" "expected a non-zero exit code. $(ctx)"; fi; }
t_out()     { case "$OUT" in *"$1"*) pass "$2";; *) fail "$2" "stdout should contain '$1'. $(ctx)";; esac; }
t_says()    { case "$OUT$ERR" in *"$1"*) pass "$2";; *) fail "$2" "output should mention '$1'. $(ctx)";; esac; }
t_eq()      { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3" "got '$(_flat "$1" 120)', expected '$(_flat "$2" 120)'"; fi; }
t_json()    { if python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$TMP/out" 2>"$TMP/pyerr"
              then pass "$1"; else fail "$1" "not valid JSON ($(tail -1 "$TMP/pyerr" | cut -c1-110)). $(ctx)"; fi; }
t_jq()      { local f="$1" n="$2"; shift 2
              if jq -e "$@" "$f" "$TMP/out" >/dev/null 2>&1; then pass "$n"; else fail "$n" "check failed: $f. $(ctx)"; fi; }
t_sql()     { # t_sql "<query returning one number>" <op> <value> "name"
              local got; got="$(sql "$1")"
              if [ -n "$got" ] && [ "$got" "$2" "$3" ]; then pass "$4"; else fail "$4" "database check: got '${got}', wanted $2 $3"; fi; }

# Messages this run has sent from this Mac, outside the one allowed conversation.
strays() { sql "SELECT COUNT(*) FROM message m WHERE m.ROWID > $BASE_ROWID AND m.is_from_me = 1 AND m.ROWID NOT IN
               (SELECT j.message_id FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE c.chat_identifier = '$TO')
               AND m.ROWID NOT IN (SELECT message_id FROM chat_recoverable_message_join)"; }
# Messages from me in the allowed conversation since the run began.
mine()   { sql "SELECT COUNT(*) FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID JOIN chat c ON c.ROWID = j.chat_id
               WHERE c.chat_identifier = '$TO' AND m.ROWID > $BASE_ROWID AND m.is_from_me = 1 AND m.associated_message_type = 0"; }

# send "<text>" — sends to the allowed number, leaves the new id in $GUID
send() {
    GUID=""
    run msg send "$TO" "$1" --json
    GUID="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"
    [ -n "$GUID" ] && SENT="$SENT $GUID"
    [ -n "$GUID" ]
}

# ── Cleanup, audit, report ───────────────────────────────────────────────────

cleanup() {
    section "cleanup"
    if [ "$KEEP" = 1 ]; then echo "  --keep: leaving this run's messages in the conversation"; return 0; fi
    local g left mine_list in_list found pass_no
    # Copies and tapbacks can arrive a few seconds after the last command, so
    # sweep until a pass finds nothing left to remove.
    sleep 3
    for pass_no in 1 2 3 4; do
        found=0
        # What this run put in the conversation: the messages it sent, the copies
        # that arrived back (the conversation is with yourself, so each one comes
        # in again with the same text), its attachments, the tapbacks on any of
        # those, and the note an unsent message leaves on the receiving side.
        mine_list="$SENT $("$CIDER" msg show "$TO" --limit 400 --json 2>/dev/null </dev/null | jq -r --arg t "$TOKEN" '.[]|select((.text // "")|contains($t))|.guid' 2>/dev/null)"
        mine_list="$mine_list $(sql "SELECT m.guid FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID JOIN chat c ON c.ROWID = j.chat_id
                   JOIN message_attachment_join aj ON aj.message_id = m.ROWID JOIN attachment a ON a.ROWID = aj.attachment_id
                   WHERE c.chat_identifier = '$TO' AND m.ROWID > $BASE_ROWID AND a.transfer_name LIKE 'cider-msg-$RUN%'")"
        in_list="$(printf '%s\n' $mine_list | grep -E '^[0-9A-Fa-f-]{36}$' | sort -u | sed "s/.*/'&'/" | paste -sd, -)"
        if [ -n "$in_list" ]; then
            mine_list="$mine_list $(sql "SELECT m.guid FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID JOIN chat c ON c.ROWID = j.chat_id
                   WHERE c.chat_identifier = '$TO' AND m.ROWID > $BASE_ROWID AND m.associated_message_type >= 2000
                   AND substr(m.associated_message_guid, -36) IN ($in_list)")"
        fi
        mine_list="$mine_list $(sql "SELECT m.guid FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID JOIN chat c ON c.ROWID = j.chat_id
                   WHERE c.chat_identifier = '$TO' AND m.ROWID > $BASE_ROWID AND m.is_from_me = 0 AND m.date_edited > 0
                   AND m.attributedBody IS NULL AND m.text IS NULL AND m.associated_message_type = 0")"
        for g in $(printf '%s\n' $mine_list | sort -u); do
            [ "$(sql "SELECT COUNT(*) FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id WHERE m.guid = '$g'")" = "0" ] && continue
            _x "$CIDER" msg delete --message "$g" >/dev/null 2>&1 </dev/null
            found=$((found+1))
        done
        [ "$found" -eq 0 ] && break
        sleep 3
    done
    left="$("$CIDER" msg show "$TO" --limit 400 --json 2>/dev/null </dev/null | jq -r --arg t "$TOKEN" '[.[]|select((.text // "")|contains($t))]|length' 2>/dev/null)"
    if [ "${left:-1}" = "0" ]; then pass "cleanup: this run's test messages are gone from the conversation"
    else fail "cleanup: this run's test messages are gone from the conversation" "$left still there"; fi
    left="$(sql "SELECT COUNT(*) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE c.chat_identifier = '$TO'")"
    if [ "$left" = "$MSGS_BEFORE" ]; then pass "cleanup: the conversation has the same number of messages as before the run ($MSGS_BEFORE)"
    else fail "cleanup: the conversation has the same number of messages as before the run ($MSGS_BEFORE)" "now $left"; fi
}

audit() {
    section "isolation audit"
    local n
    n="$(strays)"
    if [ "$n" = "0" ]; then pass "isolation: nothing was sent outside the conversation with $TO"
    else fail "isolation: nothing was sent outside the conversation with $TO" "$n message(s) from this Mac appeared in other conversations during the run"; fi
    n="$(sql "SELECT COUNT(*) FROM chat")"
    if [ -n "$n" ] && [ "$n" -ge "$CHATS_BEFORE" ]; then pass "isolation: no conversation was deleted"
    else fail "isolation: no conversation was deleted" "$CHATS_BEFORE conversations before, $n after"; fi
    n="$(sql "SELECT COUNT(*) FROM chat WHERE chat_identifier = '$TO'")"
    if [ -n "$n" ] && [ "$n" -ge 1 ]; then pass "isolation: the conversation with $TO still exists"
    else fail "isolation: the conversation with $TO still exists" "not found"; fi
    n="$(awk -F'\t' '$1>=128{print "["$2" → "$1"]"}' "$TMP/cmdlog" | sort -u | tr '\n' ' ')"
    if [ -z "$n" ]; then pass "stability: no command crashed or timed out"
    else fail "stability: no command crashed or timed out" "$n"; fi
}

report() {
    printf '\n══════════════════════════════════════════════════════════════\n'
    printf '  cider messages test report — %s — run %s\n' "$VERSION_STR" "$RUN"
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
die() { printf '\n\033[31mFATAL: %s\033[0m\n' "$*" >&2; ABORTED="$*"; exit 3; }
trap finish EXIT
trap 'ABORTED="interrupted"; exit 130' INT TERM

# ── Preflight ────────────────────────────────────────────────────────────────

section "preflight"
run --version; [ "$RC" -eq 0 ] || die "cider binary does not run: $(ctx)"
VERSION_STR="$OUT"
[ -r "$DB" ] || die "cannot read $DB (Full Disk Access?)"
BASE_ROWID="$(sql "SELECT COALESCE(MAX(ROWID), 0) FROM message")"
CHATS_BEFORE="$(sql "SELECT COUNT(*) FROM chat")"
MSGS_BEFORE="$(sql "SELECT COUNT(*) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE c.chat_identifier = '$TO'")"
case "$BASE_ROWID$CHATS_BEFORE" in ''|*[!0-9]*) die "cannot query the message database";; esac
run msg helper start
[ "$RC" -eq 0 ] || die "cider's helper could not be loaded into Messages: $(_flat "$ERR" 200)"
STARTED=1
printf '  %s, messaging only %s, run token %s\n' "$VERSION_STR" "$TO" "$TOKEN"

# Fixtures
python3 - "$TMP/cider-msg-$RUN.png" <<'PY'
import zlib, struct, sys
w, h = 160, 90
raw = b''.join(b'\x00' + bytes([40, 120, 220]) * w for _ in range(h))
def chunk(t, d):
    return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
open(sys.argv[1], 'wb').write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
                              + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b''))
PY
cat > "$TMP/contacts.json" <<EOF
[{"name": "Test Twin", "phones": [{"label": "mobile", "value": "($A) $B-$C4"}]},
 {"name": "Test Twin", "org": "Acme Inc", "phones": [{"label": "work", "value": "555-010-0199"}],
  "emails": [{"label": "work", "value": "Twin@Example.com"}]},
 {"name": "Solo Person", "phones": [{"label": "mobile", "value": "$A-$B-$C4"}]},
 {"name": "Two Numbers", "phones": [{"label": "mobile", "value": "+1 $A $B $C4"}, {"label": "home", "value": "555-010-0142"}]},
 {"name": "Zoë Ünïcode", "phones": [{"label": "mobile", "value": "555 010 0177"}]},
 {"name": "Ann Lee", "phones": [{"label": "mobile", "value": "555-010-0111"}]},
 {"name": "Ann Leeson", "phones": [{"label": "mobile", "value": "555-010-0112"}]},
 {"name": "Robert Example", "nickname": "Bubba", "phones": [{"label": "iPhone", "value": "$D10"}]},
 {"name": "No Handles At All"}]
EOF

# ═════════════════════════════════════════════════════════════════════════════

s_cli() {
    section "command line surface"
    local c bad="" subs sub missing=""
    run msg --help; t_rc 0 "cli: msg --help exits 0"; t_out "react" "cli: msg --help lists the commands"
    run --completions list
    subs="$(printf '%s\n' "$OUT" | awk '$0=="msg:"{f=1;next} /^[a-z]+:$/{f=0} f&&NF{print $1}')"
    for sub in $subs; do
        run msg "$sub" --help
        if [ "$RC" -ne 0 ] || [ -z "$OUT" ] || printf '%s' "$OUT" | grep -q 'No detailed help'; then missing="$missing $sub"; fi
    done
    if [ -z "$subs" ]; then fail "cli: every msg subcommand has --help text" "could not read the subcommand list"
    elif [ -z "$missing" ]; then pass "cli: every msg subcommand has --help text"
    else fail "cli: every msg subcommand has --help text" "no help for:$missing"; fi
    local before; before="$(mine)"
    while IFS= read -r c; do
        [ -n "$c" ] || continue
        # shellcheck disable=SC2086
        run $c
        if [ "$RC" -eq 0 ] || [ "$RC" -ge 128 ]; then bad="$bad [$c → rc=$RC]"; fi
    done <<'EOF'
msg show
msg context
msg search
msg info
msg attachments
msg export
msg check
msg send
msg send --dry-run
msg attach
msg attach onlyone
msg react
msg react x 1
msg read
msg unread
msg delete
msg delete --message
msg typing
msg edit
msg unsend
msg lookup
msg group
msg helper bogus
msg bogus-subcommand
EOF
    if [ -z "$bad" ]; then pass "cli: every msg command without its arguments exits non-zero and does not hang"
    else fail "cli: every msg command without its arguments exits non-zero and does not hang" "$bad"; fi
    t_eq "$(mine)" "$before" "cli: incomplete commands sent nothing"
    run msg group rename "$TO" "x$TOKEN"
    t_fails "cli: the group commands that are not built still say so and exit non-zero"
}

s_read() {
    section "reading (your history; output hidden in this report)"
    local sp g total f
    run_private msg list --json;            t_json "list: --json is valid JSON"
    t_jq 'length>=1 and all(.[]; has("guid") and has("index") and has("message_count"))' "list: entries have id, number and message count"
    run_private msg list --limit 2 --json;  t_jq 'length<=2' "list: --limit is honoured"
    run_private msg list --limit 3;         t_rc 0 "list: text output exits 0"
    run msg info "$TO" --json
    t_json "info: --json is valid JSON"
    t_jq '.chat_identifier==$t and (.guid|endswith($t)) and .is_group==false' "info: describes the conversation with the given number" --arg t "$TO"
    CHAT="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"
    total="$(jq -r '.message_count // empty' "$TMP/out" 2>/dev/null)"
    for sp in "$D10" "($A) $B-$C4" "$A-$B-$C4" "+1 $A $B $C4" "1$D10" "$CHAT"; do
        run msg info "$sp" --json
        t_jq '.guid==$g' "who: '$( [ "$sp" = "$CHAT" ] && echo 'the full chat id' || echo "$sp" | sed "s/$A/NNN/; s/$B/NNN/; s/$C4/NNNN/")' finds the same conversation" --arg g "$CHAT"
    done
    run_private msg show "$TO" --limit 5 --json
    t_json "show: --json is valid JSON"
    t_jq 'length<=5 and all(.[]; has("guid") and has("text") and has("date") and has("is_from_me"))' "show: --limit is honoured and entries have id, text, date, direction"
    run_private msg show "$TO" --limit 20 --sort asc --json
    t_jq '[.[].date] as $d | $d == ($d|sort)' "show: --sort asc is oldest first"
    run_private msg show "$TO" --limit 5;   t_rc 0 "show: text output exits 0"
    run_private msg show "$TO" --after 2999-01-01 --json
    t_jq 'length==0' "show: --after a future date returns nothing"
    run msg show "$TO" --after "not a date $TOKEN"
    t_fails "show: a date that cannot be read exits non-zero"
    run msg count "$TO" --json
    t_json "count: --json is valid JSON"
    t_jq '.total==($n|tonumber) and (.from_me + .from_them)==.total' "count: totals agree with info" --arg n "${total:-0}"
    run_private msg count --json;           t_json "count: overall statistics are valid JSON"
    run_private msg contacts --limit 3 --json; t_json "contacts: --json is valid JSON"
    t_jq 'length<=3' "contacts: --limit is honoured"
    run_private msg attachments "$TO" --limit 3 --json; t_json "attachments: --json is valid JSON"
    run_private msg schedule --json;        t_json "schedule: --json is valid JSON"
    run msg check "$TO";                    t_rc 0 "check: a number in your history is found"
    run msg check "$A-$B-$C4";              t_rc 0 "check: the same number in another spelling is found"
    run msg check "$OTHER";                 t_fails "check: a number not in your history exits non-zero"
    f="$TMP/export.txt"
    run msg export "$TO" -o "$f";           t_rc 0 "export: exits 0"
    if [ -s "$f" ]; then pass "export: writes a non-empty file"; else fail "export: writes a non-empty file" "$(ctx)"; fi
    for g in show info count attachments export; do
        run msg "$g" "$OTHER"
        t_fails "missing chat: $g exits non-zero for a conversation that does not exist"
    done
    run msg context "00000000-0000-0000-0000-000000000000"
    t_fails "missing message: context exits non-zero"
    run msg search "zz-no-such-text-$TOKEN-qq" --json
    t_json "search: no results is valid JSON"; t_jq 'length==0' "search: no results is an empty list"
}

s_send() {
    section "send"
    local before text g
    before="$(mine)"
    text="$TOKEN send 1"
    if send "$text"; then pass "send: reports the new message's id"; else fail "send: reports the new message's id" "$(ctx)"; return; fi
    t_jq '.ok==true and .confirmed==true and .to==$t and .service=="iMessage" and (.guid|test("^[0-9A-F-]{36}$"))' \
        "send: --json says who it went to and that Messages confirmed it" --arg t "$TO"
    g="$GUID"
    t_sql "SELECT COUNT(*) FROM message m JOIN chat_message_join j ON j.message_id=m.ROWID JOIN chat c ON c.ROWID=j.chat_id WHERE m.guid='$g' AND m.is_from_me=1 AND m.error=0 AND c.chat_identifier='$TO'" -eq 1 \
        "send: the message is in the history, from me, in the right conversation, with no error"
    run msg show "$TO" --limit 10 --json
    t_jq 'any(.[]; .guid==$g and .text==$x and .is_from_me==true)' "send: show returns the message with its text" --arg g "$g" --arg x "$text"
    run msg context "$g" --json;  t_json "context: --json is valid JSON for a message just sent"
    run msg search "$TOKEN send 1" --json
    t_jq 'any(.[]; .guid==$g)' "search: finds the message by its text" --arg g "$g"

    text="$TOKEN send 2 \"double\" 'single' back\\slash 100% %s %d \$HOME 🍎 ünï"
    if send "$text"; then
        run msg show "$TO" --limit 10 --json
        t_jq 'any(.[]; .guid==$g and .text==$x)' "send: quotes, backslash, %, \$ and emoji arrive exactly" --arg g "$GUID" --arg x "$text"
    else fail "send: quotes, backslash, %, \$ and emoji arrive exactly" "$(ctx)"; fi

    text="$TOKEN send 3 line one"$'\n'"line two"
    run_in "$text"$'\n' msg send "$TO" --json
    g="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"; [ -n "$g" ] && SENT="$SENT $g"
    run msg show "$TO" --limit 10 --json
    t_jq 'any(.[]; .guid==$g and .text==$x)' "send: text piped on stdin, with a line break, arrives exactly" --arg g "$g" --arg x "$text"

    run msg send "$TO" "$TOKEN send 4 plain output"
    t_rc 0 "send: plain output exits 0"; t_out "✓ Sent message" "send: plain output confirms the send"; t_out "id: " "send: plain output shows the id"
    g="$(printf '%s\n' "$OUT" | sed -n 's/^ *id: //p' | head -1)"; [ -n "$g" ] && SENT="$SENT $g"

    before="$(mine)"
    run msg send "$TO" "$TOKEN dry run" --dry-run
    t_rc 0 "send: --dry-run exits 0"; t_out "Would send to" "send: --dry-run says who it would go to"
    run msg send "$TO" "" ;                              t_fails "send: empty text exits non-zero"
    run msg send "$TO" "$TOKEN bad service" --service fax; t_fails "send: an unknown --service exits non-zero"
    run msg send "$OTHER" "$TOKEN must never arrive"
    t_fails "guard: sending to any other number is refused"; t_says "Refused" "guard: the refusal says why"
    run msg send "not a number or a name $TOKEN" "$TOKEN nobody"
    t_fails "send: a recipient that is neither a number nor a contact exits non-zero"

    # Chat ids. A group is only ever dry-run here: this suite never sends to one.
    local one group
    run msg send "iMessage;+;chat000000000000000001" "$TOKEN no such chat" --dry-run
    t_fails "send: a chat id that does not exist exits non-zero"
    t_says "there is no conversation" "send: and says there is no such conversation"
    one="$(sql "SELECT guid FROM chat WHERE chat_identifier = '$TO' AND style = 45 LIMIT 1")"
    run msg send "$one" "$TOKEN dry run by chat id" --dry-run --json
    t_jq '.dryRun==true and .to==$t and (.group|not)' "send: the chat id of a conversation with one person means that person" --arg t "$TO"
    group="$(sql "SELECT guid FROM chat WHERE style = 43 AND service_name = 'iMessage' LIMIT 1")"
    if [ -n "$group" ]; then
        run_private msg send "$group" "$TOKEN dry run to a group" --dry-run --json
        t_jq '.dryRun==true and .group==true and .to==$g and (.participants|length>0)' \
            "send: --dry-run takes a group's chat id and says who is in it" --arg g "$group"
        run_private msg send "$group" "$TOKEN dry run to a group" --dry-run --service SMS
        t_fails "send: a --service that is not the group's own exits non-zero"
        run_private msg send "$group" "$TOKEN must never arrive" --service SMS
        t_fails "guard: and so does the same send without --dry-run"
    else
        skip "send: --dry-run takes a group's chat id" "no group conversation in the history"
    fi
    t_eq "$(mine)" "$before" "send: dry run, bad input and refused sends sent nothing"
    t_eq "$(strays)" "0" "guard: nothing reached any other conversation"
}

s_contacts() {
    section "contacts (made-up address book)"
    local before g
    export CIDER_CONTACTS_FILE="$TMP/contacts.json"
    run msg lookup "test twin"
    t_rc 0 "lookup: exits 0 when there are matches"
    t_out "3 matches" "lookup: lists every number the name could mean"
    t_out "1. Test Twin — mobile $TO" "lookup: numbers each choice"
    t_out "last message" "lookup: shows when you last messaged a number"
    t_out "never messaged" "lookup: shows a number you have never messaged"
    run msg lookup "test twin" --json
    t_json "lookup: --json is valid JSON"
    t_jq 'length==3 and [.[].pick]==[1,2,3] and .[0].handle==$t and .[1].handle=="+15550100199" and .[1].org=="Acme Inc" and .[2].handle=="twin@example.com"' \
        "lookup: --json has the same order, with numbers written the way Messages writes them" --arg t "$TO"
    run msg lookup "zoe" --json;      t_jq 'length==1 and .[0].name=="Zoë Ünïcode"' "lookup: accents do not matter"
    run msg lookup "TEST tw" --json;  t_jq 'length==3' "lookup: case does not matter and the start of a word is enough"
    run msg lookup "ann lee" --json;  t_jq 'length==1 and .[0].name=="Ann Lee"' "lookup: an exact name does not also offer longer names"
    run msg lookup "ann" --json;      t_jq 'length==2' "lookup: a first name offers everyone with it"
    run msg lookup "bubba" --json;    t_jq 'length==1 and .[0].name=="Robert Example"' "lookup: nicknames are searched"
    run msg lookup "acme" --json;     t_jq 'length==2 and all(.[]; .name=="Test Twin")' "lookup: organizations are searched"
    run msg lookup "no handles" --json; t_jq 'length==0' "lookup: a contact with no number or email offers nothing"
    run msg lookup "nobody-$TOKEN";   t_fails "lookup: no match exits non-zero"
    run msg lookup "$A-$B-$C4";       t_out "$TO" "lookup: a number is shown the way Messages writes it"

    before="$(mine)"
    run msg send "Test Twin" "$TOKEN must not send: two people"
    t_rc 2 "pick: a name shared by two people sends nothing and exits 2"
    t_says "Nothing was sent" "pick: it says nothing was sent"; t_says "--pick" "pick: it says how to choose"
    run msg send "Ann" "$TOKEN must not send: two Anns"
    t_rc 2 "pick: two different people who have never been messaged are never guessed between"
    run msg send "Test Twin" "$TOKEN dry" --pick 2 --dry-run
    t_out "Would send to Test Twin (work +15550100199)" "pick: --pick 2 means the second number on the list"
    run msg send "Test Twin" "$TOKEN dry" --pick 3 --dry-run
    t_out "twin@example.com" "pick: --pick 3 means the third"
    run msg send "Test Twin" "$TOKEN dry" --pick 9 --dry-run
    t_fails "pick: a number that is not on the list exits non-zero"
    run msg send "Test Twin" "$TOKEN must never arrive" --pick 2
    t_fails "guard: a name that resolves to another number is still refused"
    run msg send "Nobody Named $TOKEN" "$TOKEN nobody"
    t_fails "pick: an unknown name exits non-zero"
    run msg attach "Test Twin" "$TMP/cider-msg-$RUN.png" --pick 1 --dry-run
    t_out "Would send to Test Twin (mobile $TO)" "pick: attach takes names and --pick too"
    t_eq "$(mine)" "$before" "pick: none of that sent anything"

    run msg send "Test Twin" "$TOKEN contact pick 1" --pick 1 --json
    t_jq '.ok==true and .to==$t' "pick: --pick 1 sends to the first number" --arg t "$TO"
    g="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"; [ -n "$g" ] && SENT="$SENT $g"
    run msg send "Solo Person" "$TOKEN contact solo" --json
    t_jq '.ok==true and .to==$t' "name: a name with exactly one number just sends" --arg t "$TO"
    g="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"; [ -n "$g" ] && SENT="$SENT $g"
    run msg send "Two Numbers" "$TOKEN contact two numbers" --json
    t_jq '.ok==true and .to==$t' "name: one person with two numbers gets the one already in use" --arg t "$TO"
    g="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"; [ -n "$g" ] && SENT="$SENT $g"
    run msg send "bubba" "$TOKEN contact nickname" --json
    t_jq '.ok==true and .to==$t' "name: a nickname works as a recipient" --arg t "$TO"
    g="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"; [ -n "$g" ] && SENT="$SENT $g"
    run msg info "Solo Person" --json
    t_jq '.chat_identifier==$t' "name: a contact name also works wherever a chat is expected" --arg t "$TO"
    t_eq "$(strays)" "0" "guard: nothing reached any other conversation"
    unset CIDER_CONTACTS_FILE

    section "contacts (your real address book, through the helper; output hidden)"
    run_private msg lookup "$TO" --json
    t_json "address book: lookup --json is valid JSON"
    t_jq 'length==1 and .[0].handle==$t' "address book: your own number is found" --arg t "$TO"
    run_private msg lookup "zzqx-nobody-$TOKEN";  t_fails "address book: an unknown name exits non-zero"
}

s_attach() {
    section "attach"
    local f="$TMP/cider-msg-$RUN.png" g before
    run msg attach "$TO" "$f" --json
    t_rc 0 "attach: exits 0"
    t_jq '.ok==true and .confirmed==true and .to==$t' "attach: --json says who it went to and that Messages confirmed it" --arg t "$TO"
    g="$(jq -r '.guid // empty' "$TMP/out" 2>/dev/null)"; [ -n "$g" ] && SENT="$SENT $g"
    t_sql "SELECT COUNT(*) FROM message m JOIN message_attachment_join aj ON aj.message_id=m.ROWID JOIN attachment a ON a.ROWID=aj.attachment_id WHERE m.guid='$g' AND a.transfer_name='cider-msg-$RUN.png' AND m.error=0" -eq 1 \
        "attach: the history has the message with the file attached"
    run msg attachments "$TO" --limit 5 --json
    t_jq 'any(.[]; .transfer_name==$n)' "attach: 'attachments' lists the file" --arg n "cider-msg-$RUN.png"
    before="$(mine)"
    run msg attach "$TO" "$TMP/no-such-file-$RUN.png";  t_fails "attach: a missing file exits non-zero"
    run msg attach "$TO" "$f" --dry-run;                 t_out "Would send" "attach: --dry-run sends nothing"
    run msg attach "$OTHER" "$f";                        t_fails "guard: attaching to any other number is refused"
    t_eq "$(mine)" "$before" "attach: failed, dry-run and refused attaches sent nothing"
}

# The conversation is with yourself, so every tapback also arrives back as an
# incoming one, and Messages keeps only one tapback per sender per message.
# Reacting again before the echo lands lets the echo replace the new tapback,
# so wait for it (a few seconds at most) before the next step.
echo_of() { # echo_of <message id> <tapback type>
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
        [ "$(sql "SELECT COUNT(*) FROM message WHERE is_from_me=0 AND associated_message_type=$2 AND associated_message_guid LIKE '%$1'")" != "0" ] && { sleep 1; return 0; }
        sleep 0.5
    done
    return 0
}

s_react() {
    section "react"
    local g r type
    send "$TOKEN react target" || { fail "react: could send a message to react to" "$(ctx)"; return; }
    g="$GUID"
    run msg react "$TO" "$g" love
    t_rc 0 "react: exits 0"; t_out "Added 'love'" "react: reports the tapback"
    t_sql "SELECT COUNT(*) FROM message WHERE associated_message_type=2000 AND associated_message_guid LIKE '%$g'" -ge 1 "react: the history has a love tapback on that message"
    echo_of "$g" 2000
    type=2001
    for r in like dislike laugh emphasize question; do
        run msg react "$TO" "$g" "$r"
        if [ "$RC" -eq 0 ] && [ "$(sql "SELECT COUNT(*) FROM message WHERE associated_message_type=$type AND associated_message_guid LIKE '%$g'")" -ge 1 ]; then
            pass "react: '$r' is recorded as its own kind of tapback"
        else fail "react: '$r' is recorded as its own kind of tapback" "$(ctx)"; fi
        echo_of "$g" "$type"
        type=$((type+1))
    done
    run msg react "$TO" "$g" question --remove
    t_rc 0 "react: --remove exits 0"
    t_sql "SELECT COUNT(*) FROM message WHERE associated_message_type=3005 AND associated_message_guid LIKE '%$g'" -ge 1 "react: the history shows the tapback taken back"
    echo_of "$g" 3005
    run msg react "$TO" 1 heart
    t_rc 0 "react: N picks the Nth most recent message, and 'heart' means love"
    run msg react "$TO" "$g" sparkle;                                   t_fails "react: an unknown reaction exits non-zero"
    run msg react "$TO" "00000000-0000-0000-0000-000000000000" love;    t_fails "react: a message that does not exist exits non-zero"
    run msg react "$OTHER" 1 love;                                      t_fails "react: a conversation that does not exist exits non-zero"
}

s_edit() {
    section "edit"
    local g incoming new
    send "$TOKEN edit original" || { fail "edit: could send a message to edit" "$(ctx)"; return; }
    g="$GUID"; new="$TOKEN edit changed ✎"
    run msg edit "$g" "$new"
    t_rc 0 "edit: exits 0"; t_out "Edited message" "edit: reports the edit"
    t_sql "SELECT date_edited > 0 FROM message WHERE guid='$g'" -eq 1 "edit: the history marks the message as edited"
    run msg show "$TO" --limit 12 --json
    t_jq 'any(.[]; .guid==$g and .text==$x)' "edit: show returns the new text" --arg g "$g" --arg x "$new"
    run msg edit "$g" "$TOKEN edit changed twice"
    t_rc 0 "edit: a message can be edited again"
    run_in "$TOKEN edit from stdin" msg edit "$g"
    t_rc 0 "edit: new text can be piped on stdin"
    run msg edit "00000000-0000-0000-0000-000000000000" "x";  t_fails "edit: a message that does not exist exits non-zero"
    incoming="$(sql "SELECT m.guid FROM message m JOIN chat_message_join j ON j.message_id=m.ROWID JOIN chat c ON c.ROWID=j.chat_id WHERE c.chat_identifier='$TO' AND m.is_from_me=0 AND m.associated_message_type=0 ORDER BY m.ROWID DESC LIMIT 1")"
    if [ -n "$incoming" ]; then
        run msg edit "$incoming" "$TOKEN must not edit"
        t_fails "edit: a message you received cannot be edited"
    fi
}

s_unsend() {
    section "unsend"
    local g
    send "$TOKEN unsend me" || { fail "unsend: could send a message to unsend" "$(ctx)"; return; }
    g="$GUID"
    run msg unsend "$g"
    t_rc 0 "unsend: exits 0"; t_out "Unsent message" "unsend: reports it"
    t_sql "SELECT (attributedBody IS NULL) AND date_edited > 0 FROM message WHERE guid='$g'" -eq 1 "unsend: the history shows the message retracted and its text gone"
    run msg unsend "$g";                                       t_fails "unsend: unsending twice exits non-zero"
    run msg unsend "00000000-0000-0000-0000-000000000000";     t_fails "unsend: a message that does not exist exits non-zero"
}

s_delete() {
    section "delete"
    local g total snap
    send "$TOKEN delete me" || { fail "delete: could send a message to delete" "$(ctx)"; return; }
    g="$GUID"
    run msg delete --message "$g"
    t_rc 0 "delete: --message exits 0"; t_out "Deleted message" "delete: reports it"
    t_sql "SELECT COUNT(*) FROM chat_message_join j JOIN message m ON m.ROWID=j.message_id WHERE m.guid='$g'" -eq 0 "delete: the message is gone from the conversation"
    run msg show "$TO" --limit 12 --json
    t_jq 'all(.[]; .guid!=$g)' "delete: show no longer returns it" --arg g "$g"
    run msg delete --message "$g";                                     t_fails "delete: deleting it twice exits non-zero"
    run msg delete --message "00000000-0000-0000-0000-000000000000";   t_fails "delete: a message that does not exist exits non-zero"

    # Whole-conversation delete is only taken as far as its question.
    # Count only messages that exist right now: copies of this run's own
    # messages may still be arriving, and those are not what is being checked.
    snap="$(sql "SELECT COALESCE(MAX(ROWID), 0) FROM message")"
    total="$(sql "SELECT COUNT(*) FROM chat_message_join j JOIN chat c ON c.ROWID=j.chat_id WHERE c.chat_identifier='$TO' AND j.message_id <= $snap")"
    run msg delete "$TO"
    t_out "Cancelled" "delete: a whole conversation is not deleted without an answer"
    run_in "n"$'\n' msg delete "$TO"
    t_out "Cancelled" "delete: answering n cancels"
    t_out "messages)?" "delete: the question says how many messages would go"
    t_eq "$(sql "SELECT COUNT(*) FROM chat_message_join j JOIN chat c ON c.ROWID=j.chat_id WHERE c.chat_identifier='$TO' AND j.message_id <= $snap")" "$total" "delete: the conversation is untouched after cancelling"
    run msg delete "$OTHER";  t_fails "delete: a conversation that does not exist exits non-zero"
}

s_readstate() {
    section "read and unread"
    local q="SELECT COUNT(*) FROM message m JOIN chat_message_join j ON j.message_id=m.ROWID JOIN chat c ON c.ROWID=j.chat_id WHERE c.guid LIKE 'iMessage;-;$TO' AND m.is_from_me=0 AND m.is_read=0 AND m.associated_message_type=0"
    send "$TOKEN read state" >/dev/null 2>&1; sleep 3
    run msg read "$TO"
    t_rc 0 "read: exits 0"; t_out "as read" "read: reports it"
    sleep 1; t_sql "$q" -eq 0 "read: the history has no unread incoming messages left"
    run msg unread "$TO"
    t_rc 0 "unread: exits 0"; t_out "as unread" "unread: reports it"
    sleep 1; t_sql "$q" -ge 1 "unread: the history has an unread incoming message again"
    run msg read "$TO"
    sleep 1; t_sql "$q" -eq 0 "read: marks it read again"
    run msg read "$OTHER";    t_fails "read: a conversation that does not exist exits non-zero"
    run msg unread "$OTHER";  t_fails "unread: a conversation that does not exist exits non-zero"
}

s_typing() {
    section "typing"
    run msg typing "$TO" --seconds 2
    t_rc 0 "typing: exits 0"; t_out "typing indicator" "typing: reports it"
    run msg typing "$TO" --stop;      t_rc 0 "typing: --stop exits 0"
    run msg typing "$OTHER";          t_fails "typing: a conversation that does not exist exits non-zero"
}

s_helper() {
    section "helper"
    run msg helper status;  t_rc 0 "helper: status exits 0 when loaded"; t_out "loaded in Messages" "helper: status says it is loaded"
    run msg helper path;    t_rc 0 "helper: path exits 0"
    if [ -f "$OUT" ]; then pass "helper: path names a file that exists"; else fail "helper: path names a file that exists" "$(ctx)"; fi
    run msg helper;         t_rc 0 "helper: with no argument it reports status"
}

want cli       && s_cli
want read      && s_read
want send      && s_send
want contacts  && s_contacts
want attach    && s_attach
want react     && s_react
want edit      && s_edit
want unsend    && s_unsend
want delete    && s_delete
want readstate && s_readstate
want typing    && s_typing
want helper    && s_helper

COMPLETED=1
exit 0
