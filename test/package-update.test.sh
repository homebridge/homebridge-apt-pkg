#!/usr/bin/env bash
#
# Tests for deb/usr/lib/homebridge/package-update (the job that updates the package on request),
# and for the unit and the polkit rule that belong to it.

# SC2016: the text looked for holds "$..." that must not expand here.
# shellcheck disable=SC2016

# shellcheck source=test/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=homebridge-package-update.service
JOB=$(sandbox_script deb/usr/lib/homebridge/package-update)
RESULT() { printf '%s\n' "$ROOT/var/lib/homebridge-package-update"; }
LOG() { cat "$(RESULT)/update.log"; }

fake_systemctl
fake dpkg
# "Keeps running" is checked once a second. Do not really wait for it.
fake_script sleep <<< '#!/bin/sh'

# The version and state of the package are files, so that the fake apt-get can change them.
fake_script dpkg-query << 'EOS'
#!/bin/sh
case "$*" in
  *Status-Want*) cat "$ROOT/pkg-state" ;;
  *) cat "$ROOT/pkg-version" ;;
esac
EOS
fake_script apt-cache << 'EOS'
#!/bin/sh
printf 'homebridge:\n  Installed: x\n  Candidate: %s\n  Version table:\n' "$(cat "$ROOT/pkg-candidate")"
EOS
#   FAKE_APT_FAILS="update"    that apt-get command fails (default: none)
#   FAKE_APT_FINISHES=1        "install" also finishes a package that was not set up yet
#   FAKE_APT_NO_CHANGE=1       "install" works, but the version stays the same
#   FAKE_APT_KILLS_JOB=1       "install" sends a stop signal to the job
fake_script apt-get << 'EOS'
#!/bin/sh
echo "[apt-get] $*" >> "$STUBLOG"
cp "$ROOT/var/lib/homebridge-package-update/status.json" "$ROOT/status-during-$1.json"
[ "${FAKE_APT_KILLS_JOB:-0}" = "1" ] && [ "$1" = "install" ] && kill -TERM "$PPID"
[ "$1" = "${FAKE_APT_FAILS:-}" ] && { echo "E: apt says no"; exit 100; }
[ "$1" = "install" ] && [ "${FAKE_APT_NO_CHANGE:-0}" = "0" ] && cp "$ROOT/pkg-candidate" "$ROOT/pkg-version"
[ "$1" = "install" ] && [ "${FAKE_APT_FINISHES:-0}" = "1" ] && printf 'install installed' > "$ROOT/pkg-state"
exit 0
EOS

# system <name> <installed> <offered by apt> [state]
system() {
  sandbox_new "$1"
  printf '%s' "$2" > "$ROOT/pkg-version"
  printf '%s' "$3" > "$ROOT/pkg-candidate"
  printf '%s' "${4:-install installed}" > "$ROOT/pkg-state"
}
run_job() { run_in "$ROOT/cwd" "$BASH" "$JOB"; }

section "a newer package: it is installed, and the result is written down"
system newer 2.0.31 2.0.32
run_job
assert_eq 0 "$STATUS" "exit code 0"
assert_json "$(RESULT)/status.json" '.state == "success" and .fromVersion == "2.0.31" and .toVersion == "2.0.32"' "the result says success, with both versions"
assert_json "$(RESULT)/status.json" '(.startedAt | fromdate) <= (.finishedAt | fromdate)' "it has a start and an end time"
assert_json "$ROOT/status-during-install.json" '.state == "running" and .toVersion == "2.0.32" and .finishedAt == null' "during the update it says running"
assert_eq "644 644" "$(stat -c %a "$(RESULT)/status.json" "$(RESULT)/update.log" | tr '\n' ' ' | sed 's/ $//')" "the UI can read the result and the log"
log=$(stublog)
assert_contains "$log" "--only-upgrade --no-remove" "apt may not install a removed package, or remove another one"
assert_contains "$log" "--force-confold" "settings files the admin changed are kept, and dpkg does not ask"
assert_not_contains "$log" "allow-change-held-packages" "a hold is never overruled"
assert_not_contains "$log" "allow-downgrades" "an older package is never installed"
assert_not_contains "$log" "[systemctl] start" "the service already runs, so it is not started"
assert_not_contains "$log" "[dpkg]" "nothing has to be repaired"
assert_not_contains "$log" "--reinstall" "or installed again"

section "no newer package"
system same 2.0.31 2.0.31
run_job
assert_eq 0 "$STATUS" "exit code 0"
assert_json "$(RESULT)/status.json" '.state == "up-to-date"' "the result says up-to-date"
assert_not_contains "$(stublog)" "[apt-get] install" "nothing is installed"

section "the package is on hold"
system held 2.0.31 2.0.32 "hold installed"
run_job
assert_eq 0 "$STATUS" "exit code 0"
assert_json "$(RESULT)/status.json" '.state == "held" and (.message | contains("apt-mark unhold homebridge"))' "the result says so, and how to change it"
assert_not_contains "$(stublog)" "[apt-get]" "apt is not run"

section "no network"
system offline 2.0.31 2.0.31
FAKE_APT_FAILS=update run_job
assert_eq 1 "$STATUS" "exit code 1"
assert_json "$(RESULT)/status.json" '.state == "failed" and (.message | contains("network"))' "it does not say up-to-date, because it could not look"
assert_contains "$(stublog)" "Error-Mode=any" "apt is told to report a server that can not be reached"
assert_not_contains "$(stublog)" "[apt-get] install" "nothing is installed"

section "the check for system updates is loading the lists at the same moment"
system busy 2.0.31 2.0.32
hold_lists_lock
run_job
wait
assert_eq "[other job] done" "$(stublog | head -n 1)" "the update waits for it, as apt would fail"
assert_json "$(RESULT)/status.json" '.state == "success"' "and then works"

section "another apt repository has a problem, and there is a newer package"
system other-repo 2.0.31 2.0.32
FAKE_APT_FAILS=update run_job
assert_json "$(RESULT)/status.json" '.state == "success"' "the package is still updated"

section "an earlier update was cut off: the new version is there, but not set up"
system half-done 2.0.32 2.0.32 "install unpacked"
mkdir -p "$ROOT/var/lib/homebridge-apt-pkg"
touch "$ROOT/var/lib/homebridge-apt-pkg/was-running"
FAKE_ACTIVE=0 FAKE_APT_FINISHES=1 run_job
assert_contains "$(stublog)" "--configure -a" "dpkg finishes its own work, or apt refuses to start"
assert_contains "$(stublog)" "--no-remove --reinstall" "apt installs the package again: its files can be a mix"
assert_contains "$(stublog)" "[systemctl] start homebridge.service" "Homebridge is started again"
system half-done-stopped 2.0.32 2.0.32 "install unpacked"
FAKE_ACTIVE=0 FAKE_APT_FINISHES=1 run_job
assert_json "$(RESULT)/status.json" '.state == "success"' "when the admin had stopped Homebridge, the package is repaired too"
assert_not_contains "$(stublog)" "[systemctl] start" "and Homebridge stays stopped"
system half-done-fails 2.0.32 2.0.32 "install half-configured"
run_job
assert_json "$(RESULT)/status.json" '.state == "failed"' "when apt can not finish it, the result does not say up-to-date"

section "the package is not in the apt repositories (installed from a file)"
system no-repo 2.0.31 "(none)"
run_job
assert_json "$(RESULT)/status.json" '.state == "failed" and .toVersion == null' "the result says failed"
assert_not_contains "$(stublog)" "[apt-get] install" "nothing is installed"

section "apt fails"
system apt-fails 2.0.31 2.0.32
FAKE_APT_FAILS=install run_job
assert_eq 1 "$STATUS" "exit code 1"
assert_json "$(RESULT)/status.json" '.state == "failed"' "the result says failed"
assert_contains "$(LOG)" "E: apt says no" "the reason is in the log"

section "apt says it worked, but the version did not change"
system no-change 2.0.31 2.0.32
FAKE_APT_NO_CHANGE=1 run_job
assert_json "$(RESULT)/status.json" '.state == "failed" and (.message | contains("2.0.32"))' "the result says failed"

section "Homebridge does not run after the update"
# Active before the update, and after it only once it was started.
#   FAKE_START_STATUS=1    it can not be started
#   FAKE_CRASHES=1         it starts, but stops right away: a new process every time
fake_script systemctl << 'EOS'
#!/bin/sh
echo "[systemctl] $*" >> "$STUBLOG"
case "$1" in
  is-active) [ "$(cat "$ROOT/pkg-version")" = "2.0.31" ] || [ -e "$ROOT/started" ] ;;
  start) [ "${FAKE_START_STATUS:-0}" = "0" ] && touch "$ROOT/started" ;;
  show)
    [ "${FAKE_CRASHES:-0}" = "1" ] && echo x >> "$ROOT/started"
    echo "10$(wc -l < "$ROOT/started")" ;;
esac
EOS
system not-running 2.0.31 2.0.32
run_job
assert_contains "$(stublog)" "[systemctl] start homebridge.service" "it is started"
assert_json "$(RESULT)/status.json" '.state == "success"' "the result says success"
system not-starting 2.0.31 2.0.32
FAKE_START_STATUS=1 run_job
assert_json "$(RESULT)/status.json" '.state == "failed" and (.message | contains("does not run"))' "when it can not be started, the result says so"
system crashing 2.0.31 2.0.32
FAKE_CRASHES=1 run_job
assert_json "$(RESULT)/status.json" '.state == "failed" and (.message | contains("does not run"))' "when it stops again right away, the result says so"
fake_systemctl

section "the admin had stopped Homebridge"
system stopped 2.0.31 2.0.32
FAKE_ACTIVE=0 run_job
assert_json "$(RESULT)/status.json" '.state == "success"' "the package is updated"
assert_not_contains "$(stublog)" "[systemctl] start" "the service stays stopped"

section "the job is stopped half-way"
system stopped-job 2.0.31 2.0.32
FAKE_APT_KILLS_JOB=1 run_job
assert_eq 1 "$STATUS" "exit code 1"
assert_json "$(RESULT)/status.json" '.state == "failed" and (.message | contains("stopped"))' "the result does not stay on running"

section "a second run starts with an empty log"
system twice 2.0.31 2.0.32
FAKE_APT_FAILS=install run_job
run_job
assert_not_contains "$(LOG)" "E: apt says no" "the log is the one of the last run"

section "the unit and the polkit rule"
unit_file="$REPO/deb/usr/lib/systemd/system/$UNIT"
rules=$(cat "$REPO/deb/usr/share/polkit-1/rules.d/homebridge.rules")
assert_contains "$(cat "$unit_file")" "ExecStart=/usr/lib/homebridge/package-update" "the unit runs the script"
assert_eq "" "$(grep -E '^\[Install\]|^WantedBy' "$unit_file")" "the unit does not start by itself"
assert_contains "$rules" 'action.lookup("unit") == "'"$UNIT"'"' "the rule is for this unit only"
assert_contains "$rules" 'action.lookup("verb") == "start"' "the rule only allows a start"
assert_contains "$(cat "$REPO/deb/debian/homebridge.install")" "usr/lib/systemd/system/$UNIT" "the unit is in the package"
assert_eq "" "$(grep -rn "$UNIT" "$REPO"/deb/debian/{preinst,postinst,prerm,postrm})" "the package scripts never touch the job that runs them"

finish
