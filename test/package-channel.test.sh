#!/usr/bin/env bash
#
# Tests for deb/usr/lib/homebridge/package-channel (sets the channel that updates come from), and
# for the unit and the polkit rule that belong to it.

# shellcheck source=test/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=homebridge-package-channel@.service
JOB=$(sandbox_script deb/usr/lib/homebridge/package-channel)
SOURCE() { printf '%s\n' "$ROOT/etc/apt/sources.list.d/homebridge.list"; }

line() { printf 'deb [signed-by=/usr/share/keyrings/homebridge.gpg] https://repo.homebridge.io %s main\n' "$1"; }
# system <name> <text of the source file>
system() {
  sandbox_new "$1"
  mkdir -p "$ROOT/etc/apt/sources.list.d"
  printf '%s\n' "$2" > "$(SOURCE)"
}
run_job() { run_in "$ROOT/cwd" "$BASH" "$JOB" "$@"; }

section "a change to each channel"
for change in "stable beta" "beta alpha" "alpha stable" "legacy stable" "beta beta"; do
  read -r from to <<< "$change"
  system "$from-$to" "$(line "$from")"
  run_job "$to"
  assert_eq 0 "$STATUS" "$from to $to: exit code 0"
  assert_eq "$(line "$to")" "$(cat "$(SOURCE)")" "only the channel is changed"
done
assert_eq "homebridge.list" "$(ls "$ROOT/etc/apt/sources.list.d")" "no other file is left behind"

section "the rest of the file stays as it is"
system other-lines "# my notes, stable main
# $(line alpha)
deb https://example.com stable main
deb [arch=arm64] http://repo.homebridge.io/  stable  main # stable main"
chmod 640 "$(SOURCE)"
run_job beta
assert_eq "# my notes, stable main
# $(line alpha)
deb https://example.com stable main
deb [arch=arm64] http://repo.homebridge.io/  beta  main # stable main" "$(cat "$(SOURCE)")" "comments, options and other repositories are not touched"
assert_eq 640 "$(stat -c %a "$(SOURCE)")" "the file keeps its rights"

section "tabs and extra spaces, which apt accepts too"
system tabs "$(printf '  deb\t[arch=arm64]\thttps://repo.homebridge.io\tstable\tmain')"
run_job beta
assert_eq 0 "$STATUS" "exit code 0"
assert_eq "$(printf '  deb\t[arch=arm64]\thttps://repo.homebridge.io\tbeta\tmain')" "$(cat "$(SOURCE)")" "only the channel is changed"

section "two changes at the same moment"
system same-moment "$(line stable)"
# the second one runs from start to end while the first one is half-way
fake_script sync << 'EOS'
#!/bin/sh
[ -n "${SECOND:-}" ] || SECOND=1 "$RUN_WITH" "$RUN_JOB" alpha
EOS
RUN_WITH="$BASH" RUN_JOB="$JOB" run_job beta
rm "$FAKEBIN/sync"
assert_eq 0 "$STATUS" "the first one does not fail"
assert_contains "$OUT" "come from the alpha channel" "and neither does the second one"
assert_eq "$(line beta)" "$(cat "$(SOURCE)")" "the one that ends last sets its own channel"
assert_eq "homebridge.list" "$(ls "$ROOT/etc/apt/sources.list.d")" "no other file is left behind"

section "a channel that can not be chosen"
for channel in legacy test "" "beta main" "beta/;id" ../beta; do
  system wrong "$(line stable)"
  run_job "$channel"
  assert_eq 1 "$STATUS" "\"$channel\": exit code 1"
  assert_eq "$(line stable)" "$(cat "$(SOURCE)")" "nothing is changed"
done

section "the channel is not set in the usual way"
system two "$(line stable)
$(line beta)"
before=$(cat "$(SOURCE)")
run_job alpha
assert_eq 1 "$STATUS" "two lines: exit code 1"
assert_contains "$OUT" "has 2 lines" "it says why"
assert_eq "$before" "$(cat "$(SOURCE)")" "nothing is changed"
for second in '\tdeb\thttps://repo.homebridge.io\tbeta\tmain' 'deb "https://repo.homebridge.io" beta main'; do
  system two-forms "$(line stable)
$(printf '%b' "$second")"
  before=$(cat "$(SOURCE)")
  run_job alpha
  assert_eq 1 "$STATUS" "a second line in another form: exit code 1"
  assert_eq "$before" "$(cat "$(SOURCE)")" "nothing is changed"
done
system other-form 'deb "https://repo.homebridge.io" stable main'
run_job beta
assert_eq 1 "$STATUS" "one line, in a form this script does not know: exit code 1"
assert_contains "$OUT" "not changed" "it does not say that it worked"
system none "# $(line stable)"
run_job beta
assert_eq 1 "$STATUS" "only a line that is turned off: exit code 1"
assert_eq "# $(line stable)" "$(cat "$(SOURCE)")" "nothing is changed"
system no-file ""
rm "$(SOURCE)"
run_job beta
assert_eq 1 "$STATUS" "no file: exit code 1"
assert_contains "$OUT" "does not exist" "it says why"
assert_missing "$(SOURCE)" "the file is not made"

section "the file can not be written"
system no-write "$(line stable)"
fake_failing mv
run_job beta
assert_eq 1 "$STATUS" "exit code 1"
assert_eq "$(line stable)" "$(cat "$(SOURCE)")" "the old file is still there"
assert_eq "homebridge.list" "$(ls "$ROOT/etc/apt/sources.list.d")" "no half file is left behind"
rm "$FAKEBIN/mv"

section "the unit and the polkit rule"
unit_file="$REPO/deb/usr/lib/systemd/system/$UNIT"
rules=$(cat "$REPO/deb/usr/share/polkit-1/rules.d/homebridge.rules")
assert_contains "$(cat "$unit_file")" "ExecStart=/usr/lib/homebridge/package-channel %i" "the unit runs the script with the channel"
assert_eq "" "$(grep -E '^\[Install\]|^WantedBy' "$unit_file")" "the unit does not start by itself"
assert_eq '"homebridge-package-channel@alpha.service" "homebridge-package-channel@beta.service" "homebridge-package-channel@stable.service"' \
  "$(grep -oE '"homebridge-package-channel@[^"]*"' <<< "$rules" | sort | tr '\n' ' ' | sed 's/ $//')" "the rule is for these three channels only"
assert_eq "$(grep -c 'systemd1.manage-units' <<< "$rules")" "$(grep -c 'action.lookup("verb") == "start"' <<< "$rules")" "the rules only allow a start"
assert_contains "$(cat "$REPO/deb/debian/homebridge.install")" "usr/lib/systemd/system/$UNIT" "the unit is in the package"

finish
