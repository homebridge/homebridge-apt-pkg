#!/usr/bin/env bash
#
# Tests for deb/usr/lib/homebridge/system-update-check (the job that gets the lists of system
# updates), and for the unit and the polkit rule that belong to it.

# SC2016: the text looked for holds "$..." that must not expand here.
# shellcheck disable=SC2016

# shellcheck source=test/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=homebridge-system-update-check.service
JOB=$(sandbox_script deb/usr/lib/homebridge/system-update-check)
RESULT() { printf '%s\n' "$ROOT/var/lib/homebridge-system-update"; }
run_job() { run_in "$ROOT/cwd" "$BASH" "$JOB" "$@"; }

#   FAKE_APT_FAILS=1       a list could not be loaded
#   FAKE_APT_KILLS_JOB=1   sends a stop signal to the job
fake_script apt-get << 'EOS'
#!/bin/sh
echo "[apt-get] $*" >> "$STUBLOG"
cp "$ROOT/var/lib/homebridge-system-update/check.json" "$ROOT/during.json"
[ "${FAKE_APT_KILLS_JOB:-0}" = "1" ] && kill -TERM "$PPID"
[ "${FAKE_APT_FAILS:-0}" = "1" ] && { echo "E: apt says no"; exit 100; }
exit 0
EOS

section "the lists are loaded"
sandbox_new works
run_job
assert_eq 0 "$STATUS" "exit code 0"
assert_json "$(RESULT)/check.json" '.state == "success"' "the result says success"
assert_json "$(RESULT)/check.json" '(.startedAt | fromdate) <= (.finishedAt | fromdate)' "it has a start and an end time"
assert_json "$ROOT/during.json" '.state == "running" and .finishedAt == null' "during the check it says running"
assert_eq "755 644 644" "$(stat -c %a "$(RESULT)" "$(RESULT)/check.json" "$(RESULT)/check.log" | tr '\n' ' ' | sed 's/ $//')" "the UI can read the result and the log"
assert_eq "[apt-get] update -o APT::Update::Error-Mode=any" "$(stublog)" "it only gets the lists: nothing is installed"

section "text from outside is not used"
sandbox_new arguments
run_job install evil
assert_eq "[apt-get] update -o APT::Update::Error-Mode=any" "$(stublog)" "arguments are left out"

section "a list can not be loaded"
sandbox_new fails
FAKE_APT_FAILS=1 run_job
assert_eq 1 "$STATUS" "exit code 1"
assert_json "$(RESULT)/check.json" '.state == "failed" and (.message | contains("network")) and .finishedAt != null' "the result says so"
assert_contains "$(cat "$(RESULT)/check.log")" "E: apt says no" "the reason is in the log"
run_job
assert_json "$(RESULT)/check.json" '.state == "success"' "a second run replaces the result"
assert_not_contains "$(cat "$(RESULT)/check.log")" "E: apt says no" "and the log"

section "the package update is loading the lists at the same moment"
sandbox_new busy
hold_lists_lock
run_job
wait
assert_eq "[other job] done" "$(stublog | head -n 1)" "the check waits for it, as apt would fail"
assert_json "$(RESULT)/check.json" '.state == "success"' "and then works"

section "the job is stopped half-way"
sandbox_new stopped
FAKE_APT_KILLS_JOB=1 run_job
assert_eq 1 "$STATUS" "exit code 1"
assert_json "$(RESULT)/check.json" '.state == "failed" and (.message | contains("stopped"))' "the result does not stay on running"

section "the unit and the polkit rule"
unit_file="$REPO/deb/usr/lib/systemd/system/$UNIT"
rules=$(cat "$REPO/deb/usr/share/polkit-1/rules.d/homebridge.rules")
assert_contains "$(cat "$unit_file")" "ExecStart=/usr/lib/homebridge/system-update-check" "the unit runs the script"
assert_eq "" "$(grep -E '^\[Install\]|^WantedBy' "$unit_file")" "the unit does not start by itself"
assert_contains "$rules" 'action.lookup("unit") == "'"$UNIT"'"' "the rule is for this unit only"
assert_eq "$(grep -c 'systemd1.manage-units' <<< "$rules")" "$(grep -c 'action.lookup("verb") == "start"' <<< "$rules")" "the rules only allow a start"
assert_contains "$(cat "$REPO/deb/debian/homebridge.install")" "usr/lib/systemd/system/$UNIT" "the unit is in the package"

finish
