#!/usr/bin/env bash
##( header
# Test Suite for pkgman (CLI) + pkglib (handlers)
##) header
set -euo pipefail
source ../.common/test-common
NAME="pkgman"; TOOL="./pkgman"

# CI insurance: no descendant process may ever block reading this suite's stdin
# (same failure class as a read-loop eating input — a hung child shows up as a
# killed CI job with truncated logs).
exec </dev/null

# TEMPORARY CI DIAGNOSTIC (remove after the macOS-lane kill is found): trace every
# section + exit into a file that ci.yml dumps in an always() step, immune to the
# stdout truncation seen when the job dies.
PKGTRACE="${PKGTRACE:-/tmp/pkgman-trace.log}"
: > "$PKGTRACE" || PKGTRACE=/dev/null
echo "SUITE START $(date +%s) bash=$BASH_VERSION" >> "$PKGTRACE"
trap 'echo "SUITE EXIT code=$? at ${FUNCNAME[0]:-main}" >> "$PKGTRACE"' EXIT
_section_header() {
  echo "SECTION: ${1:-?} $(date +%s)" >> "$PKGTRACE"
  # shellcheck disable=SC2154  # _BLU/_RST are assigned by ../.common/test-common at source time
  echo -e "${_BLU}Testing: ${1:-?}${_RST}"
}

# Platform-parameterized fixtures: the committed mocks/fixture*.manifest are
# mac-flavored EXAMPLES. CI also runs on linux, where mac-tagged rows are
# (correctly) filtered by _tags_match — so mac-hardcoded expectations fail there.
# Tests therefore use generated copies carrying THIS platform's os tag, and the
# OTHER platform's tag for the row that must be filtered out (delta).
THIS_OS=$([ "$(uname)" = "Darwin" ] && echo mac || echo linux)
OTHER_OS=$([ "$THIS_OS" = "mac" ] && echo linux || echo mac)
FIX_A=$(mktemp "${TMPDIR:-/tmp}/fixture-a-XXXXXX")
FIX_B=$(mktemp "${TMPDIR:-/tmp}/fixture-b-XXXXXX")
sed -e "s/| mac,/| ${THIS_OS},/" -e "s/| linux[[:space:]]*\$/| ${OTHER_OS}/" ./mocks/fixture.manifest > "$FIX_A"
grep -v '^beta ' "$FIX_A" > "$FIX_B"

test_pkglib_loads() {
  _section_header "pkglib sources + full handler matrix"
  assert_ok bash -n ./pkglib "pkglib syntax"
  # shellcheck disable=SC1091
  source ./pkglib
  local mgrs="brew apt dnf github download mas script cargo go pipx npm cask dmg"
  local ops="validate install update uninstall status"
  local m o
  for m in $mgrs; do for o in $ops; do
    assert_ok declare -F "pkglib.$m.$o" "pkglib.$m.$o exists"
  done; done
  assert_ok declare -F pkglib.common.install "common template present"
  assert_ok declare -F pkglib.common.update "common template present"
  assert_ok declare -F pkglib.common.uninstall "common template present"
  assert_ok declare -F loam.confirm "pkglib provides loam.confirm"
}

setup_cfg() { PKGMAN_CONFIG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pkgman-cfg-XXXXXX"); export PKGMAN_CONFIG_DIR; }

test_cli_basics() {
  _section_header "CLI basics"
  setup_cfg
  assert_ok $TOOL version "version exits 0"
  assert_ok $TOOL help "help exits 0"
  assert_contains "$($TOOL help 2>&1)" "install-all" "help mentions install-all"
  assert_fail $TOOL definitely-not-a-cmd "unknown command fails"
}

test_add_and_install() {
  _section_header "P0: add + install via script handler"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")
  # --name=demo exercises the generic --key=value kwarg parser and must actually
  # flow through to pkglib: _cmd_add parses it into _kwargs_keys/_kwargs_values but
  # was never forwarding them to _cmd_add_unified, which re-split ITS OWN 12 fixed
  # params instead, writing bogus metadata (demo.script=default, demo.demo=false).
  # Now repaired: kwargs are forwarded and demo.name=demo lands in the index, so the
  # mock receives --name=demo and creates its marker as "demo" (not "mock-pkg").
  assert_ok $TOOL add script demo --source "$PWD/mocks/mock-pkg" --detail "demo pkg" --name=demo "add succeeds"
  assert_ok grep -q '^demo.manager=script' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "metadata written to index"
  assert_ok grep -q '^demo.name=demo' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "kwarg metadata forwarded correctly"
  assert_fail grep -q '^demo.script=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "no bogus demo.script metadata"
  assert_fail grep -q '^demo.demo=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "no bogus demo.demo metadata"
  assert_ok $TOOL install demo "install runs the mock"
  assert_file_exists "$MOCK_STATE/demo" "mock marker created with forwarded --name"
  assert_contains "$($TOOL status demo 2>&1)" "installed" "status sees installed"
}

test_tags_matcher() {
  _section_header "tag filter semantics"
  # assert_ok/assert_fail treat all-but-last args as an argv array (not a shell
  # string to re-parse), so each case is passed as separate unquoted tokens.
  assert_ok   $TOOL __tags-match ''               mac macmini "empty tags match all"
  assert_ok   $TOOL __tags-match 'mac,linux'      mac macmini "os tag matches"
  assert_fail $TOOL __tags-match 'linux'          mac macmini "wrong os rejected"
  assert_ok   $TOOL __tags-match 'mac,macmini'    mac macmini "host tag matches"
  assert_fail $TOOL __tags-match 'mac,laptop'     mac macmini "wrong host rejected"
  assert_ok   $TOOL __tags-match 'laptop,macmini' mac macmini "multi-host includes ours"
  # host vocabulary is NOT hardcoded (#7): any host token works, `optional` is never a host
  assert_ok   $TOOL __tags-match 'mac,bytepod'   mac bytepod  "arbitrary host tag (bytepod) matches"
  assert_fail $TOOL __tags-match 'mac,bytepod'   mac laptop   "arbitrary host tag rejects a different host"
  assert_ok   $TOOL __tags-match 'server'        linux server "bare host tag matches on right host"
  assert_ok   $TOOL __tags-match 'mac,optional'  mac bytepod  "optional is a keyword, not a host filter"
  assert_fail $TOOL __tags-match 'linux,edge'    linux server "unknown host 'edge' still filters (≠ server)"
  assert_eq 0 "$(grep -cE '(^|[^A-Za-z_])hostname([^A-Za-z_-]|$)' ./pkgman)" "no hostname derivation in pkgman"
}

test_cask_source_default() {
  _section_header "#9: cask defaults source to the package name (no explicit source= needed)"
  # cask is a macOS-only manager; `add cask` on linux correctly fails the OS-compat gate.
  [[ "$(uname)" == "Darwin" ]] || return 0
  setup_cfg
  assert_ok $TOOL add cask raycast --detail "launcher" "add cask with no --source succeeds"
  assert_ok grep -q '^raycast.source=raycast' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "cask source defaulted to the name"
}

test_manifest_bad_row_skips_and_signals() {
  _section_header "#8: an unusable row is skipped (run continues) AND the run exits nonzero"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")
  local _m; _m=$(mktemp "${TMPDIR:-/tmp}/badrow-manifest-XXXXXX")
  # a github row missing required dest=/artifact= fails validation; a good script row follows it
  printf 'ghbad | github | broken row | source=owner/repo | %s\ngood  | script | ok row | source=./mocks/mock-pkg!name=good | %s\n' "$THIS_OS" "$THIS_OS" > "$_m"
  assert_fail $TOOL install "$_m" --host macmini "manifest with an unusable row exits nonzero (not u.die mid-run)"
  assert_file_exists "$MOCK_STATE/good" "the good row AFTER the bad one still installed — the run was not aborted"
  rm -f "$_m"
}

test_resolve_source_pkgman_dir() {
  _section_header "#11: script source search includes pkgman's own dir (dogfood provision)"
  # shellcheck disable=SC1091
  source ./pkglib
  local _p; _p=$(_pkglib.resolve_source_path pkgboot)
  assert_contains "$_p" "/pkgboot" "resolves a script that lives beside pkgman itself"
  assert_ok test -x "$_p" "resolved path is executable"
}

test_tags_metadata() {
  _section_header "tags metadata flows into index"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")
  assert_ok $TOOL add script tagged --source "$PWD/mocks/mock-pkg" --detail "tagged pkg" --tags=mac,laptop "add with tags succeeds"
  assert_ok grep -q '^tagged.tags=mac,laptop' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "tags metadata written to index"
  assert_ok $TOOL list-all "list-all still works"
  assert_ok $TOOL info tagged "info still works"
}

test_download_status_precedence() {
  _section_header "pkglib.download.status: file/dir/missing"
  source ./pkglib
  local d; d=$(mktemp -d "${TMPDIR:-/tmp}/dl-XXXXXX")
  touch "$d/f"; mkdir "$d/dir"
  assert_eq "installed" "$(pkglib.download.status f false --dest="$d" --artifact=f)"    "file → installed"
  assert_eq "installed" "$(pkglib.download.status dir false --dest="$d" --artifact=dir)" "dir → installed"
  assert_eq "missing"   "$(pkglib.download.status nope false --dest="$d" --artifact=nope)" "absent → missing"
  rm -rf "$d"
}

test_smoke_all_subcommands() {
  _section_header "P0: --dry-run=cmd smoke across the router"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")
  $TOOL add script demo --source "$PWD/mocks/mock-pkg" --detail demo --name=demo >/dev/null

  local c
  for c in list-all list-packages list-scopes "status demo" "info demo" \
           "install demo" "update demo" "sync demo" "uninstall demo" \
           install-all update-all sync-all "remove demo"; do
    # shellcheck disable=SC2086  # intentional word-splitting: $c is a command+args string built above
    assert_ok $TOOL --dry-run=cmd $c "dry-run=cmd: $c"
  done

  # provision brew resolves its "pkgboot" script source via pkglib's search path
  # (../bin, ../ins, $HOME/.local/bin, /usr/local/bin, PATH) - none of which include
  # this repo's pkgman/pkgboot. Make the test hermetic with a scratch HOME instead of
  # touching the real ~/.local/bin (see Task 5's report for the same finding).
  local _scratch_home; _scratch_home=$(mktemp -d "${TMPDIR:-/tmp}/pkgboot-home-XXXXXX")
  mkdir -p "$_scratch_home/.local/bin"
  ln -s "$PWD/pkgboot" "$_scratch_home/.local/bin/pkgboot"
  HOME="$_scratch_home" assert_ok $TOOL --dry-run=cmd provision brew "dry-run=cmd: provision brew"
}

test_cask_handler() {
  _section_header "cask handler via fake brew"
  source ./pkglib
  local fake; fake=$(mktemp -d "${TMPDIR:-/tmp}/fakebrew-XXXXXX")
  cat > "$fake/brew" <<'EOF'
#!/bin/bash
echo "BREW $*" >> "${FAKE_BREW_LOG:?}"
case "$1" in list) exit 1;; *) exit 0;; esac
EOF
  chmod +x "$fake/brew"
  export FAKE_BREW_LOG="$fake/log"

  # Save original PATH and restore it after test
  local _orig_path="$PATH"
  PATH="$fake:$PATH"

  pkglib.cask.install somecask false >/dev/null 2>&1 || true
  assert_ok grep -q 'BREW install --cask somecask' "$FAKE_BREW_LOG" "install maps to brew install --cask"
  assert_eq "missing" "$(pkglib.cask.status somecask false)" "status missing when list fails"

  # Restore PATH
  PATH="$_orig_path"

  # Cleanup
  rm -rf "$fake"
}

test_dmg_handler_delegates() {
  _section_header "dmg handler delegates to download"
  source ./pkglib
  for o in validate install update uninstall status; do
    assert_ok declare -F pkglib.dmg.$o "pkglib.dmg.$o exists"
  done
}

test_manifest_install() {
  _section_header "P1: manifest ingestion (install mode)"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")

  assert_ok $TOOL install "$FIX_A" --host macmini "manifest install runs"
  assert_file_exists "$MOCK_STATE/alpha"   "untagged row installed"
  assert_file_exists "$MOCK_STATE/beta"    "matching host row installed"
  assert_file_exists "$MOCK_STATE/epsilon" "untagged row with version= kwarg installed"
  assert_ok test ! -f "$MOCK_STATE/gamma" "laptop-tagged row filtered out"
  assert_ok test ! -f "$MOCK_STATE/delta" "linux-tagged row filtered out on mac"

  assert_ok grep -q "^beta.tags=${THIS_OS},macmini" "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "tags persisted"
  assert_ok grep -q '^beta.manager=script' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "manager metadata persisted"
  assert_ok grep -q '^epsilon.version=1.2.3' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "applicable row's version= kwarg lands in the index"
  assert_ok grep -q '^beta.install_method=pkgman' "$PKGMAN_CONFIG_DIR/status.cfg" "install_method=pkgman recorded"
  assert_ok grep -q '^beta.status=installed' "$PKGMAN_CONFIG_DIR/status.cfg" "status=installed recorded"

  # idempotent second pass: already-tracked/installed rows are left alone, no failure
  assert_ok $TOOL install "$FIX_A" --host macmini "second pass clean"
  assert_ok grep -q '^beta.status=installed' "$PKGMAN_CONFIG_DIR/status.cfg" "status remains installed after second pass"
  assert_contains "$($TOOL status beta 2>&1)" "installed" "status command still sees beta as installed"

  # unknown handler in a row warns + skips rather than aborting the manifest
  local _bad; _bad=$(mktemp "${TMPDIR:-/tmp}/bad-manifest-XXXXXX")
  printf 'zzz | not-a-real-handler | bogus | | \nalpha2 | script | mock A2 | source=./mocks/mock-pkg!name=alpha2 | \n' > "$_bad"
  assert_ok $TOOL install "$_bad" --host macmini "manifest with unknown handler row still exits 0"
  assert_file_exists "$MOCK_STATE/alpha2" "valid row after unknown-handler row still installed"
  rm -f "$_bad"

  # --host required for manifest mode
  assert_fail $TOOL install "$FIX_A" "manifest without --host fails"
}

test_sync_prune() {
  _section_header "P1: sync --prune converges, never touches manual"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")
  assert_ok $TOOL install "$FIX_A" --host macmini "manifest install runs (alpha+beta+epsilon in)"
  assert_ok $TOOL add script manual1 --source "$PWD/mocks/mock-pkg" --detail m --name=manual1 "manual1 tracked add-only (never installed via pkgman)"

  # Honest precondition (the brief assumes add-only => literal install_method=manual;
  # in reality nothing sets install_method until a successful `install`, so an
  # add-only package has NO install_method key at all yet - see report). Either way
  # the property this safety test actually depends on is "not install_method=pkgman",
  # so that's what we assert here, against the real status file.
  assert_fail grep -q '^manual1.install_method=pkgman' "$PKGMAN_CONFIG_DIR/status.cfg" "manual1 precondition: not install_method=pkgman"

  # sync manifest-B (beta row removed): report-only without --prune
  local out; out=$($TOOL sync "$FIX_B" --host macmini 2>&1)
  assert_contains "$out" "beta" "undeclared beta reported"
  assert_file_exists "$MOCK_STATE/beta" "beta NOT removed without --prune"
  assert_ok grep -q '^beta.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "beta still tracked without --prune"

  # --dry-run --prune: prints the plan, performs no removal
  local dryout; dryout=$($TOOL sync "$FIX_B" --host macmini --prune --dry-run 2>&1)
  assert_contains "$dryout" "beta" "dry-run prune plan mentions beta"
  assert_file_exists "$MOCK_STATE/beta" "beta NOT removed under --dry-run --prune"
  assert_ok grep -q '^beta.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "beta still tracked under --dry-run --prune"

  # real prune, --force skips the confirm: beta uninstalled + untracked; alpha + manual1 untouched
  assert_ok $TOOL sync "$FIX_B" --host macmini --prune --force "prune runs"
  assert_ok test ! -f "$MOCK_STATE/beta" "beta uninstalled"
  assert_fail grep -q '^beta.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "beta untracked"
  assert_file_exists "$MOCK_STATE/alpha" "alpha survives"
  assert_ok grep -q '^manual1.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "manual package never pruned"

  # sync <manifest> without --host fails, same contract as install <manifest>
  assert_fail $TOOL sync "$FIX_B" "sync manifest without --host fails"
}

test_sync_prune_typo_handler_fails_safe() {
  _section_header "P1: sync --prune - typo'd handler still declares its package (fails safe)"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")
  assert_ok $TOOL install "$FIX_A" --host macmini "manifest install runs (alpha+beta+epsilon in)"
  assert_file_exists "$MOCK_STATE/alpha" "alpha installed before the typo'd re-sync"

  # Same rows as fixture.manifest, but alpha's handler is typo'd ('scritp' for
  # 'script'). A parse problem (unknown handler) must never escalate into a
  # destructive prune: _manifest_apply will warn+skip the row (can't install
  # it), but _manifest_declared_names must still count alpha as declared, so
  # prune leaves the already-installed/tracked package alone.
  local _typo; _typo=$(mktemp "${TMPDIR:-/tmp}/typo-manifest-XXXXXX")
  # Same rows as the generated FIX_A, but alpha's handler typo'd — derive from
  # FIX_A so the os tags stay platform-correct (see the fixture note at the top).
  sed 's/^alpha \([ ]*\)| script /alpha \1| scritp /' "$FIX_A" > "$_typo"
  assert_ok grep -q '| scritp ' "$_typo" "typo fixture sanity: alpha handler is typo'd"

  local out; out=$($TOOL sync "$_typo" --host macmini --prune --force 2>&1)
  assert_contains "$out" "unknown handler" "apply still warns about the typo'd handler"
  assert_file_exists "$MOCK_STATE/alpha" "alpha marker survives despite typo'd handler"
  assert_ok grep -q '^alpha.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "alpha still tracked in the index"
  rm -f "$_typo"
}

test_manifest_no_trailing_newline_last_row() {
  _section_header "P1: manifest with NO trailing newline - last row must not be dropped/pruned"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")

  # `while IFS='|' read ...` silently drops a final line with no trailing
  # newline unless the loop condition also accepts the last (failed-read)
  # iteration. Build a manifest with printf '%s' (deliberately NO trailing
  # newline) whose LAST row is a script-mock package, and prove both that
  # `install` still installs it and that `sync --prune` never treats it as
  # undeclared (which would wrongfully uninstall a package that IS in the
  # file, just on its unterminated last line).
  local _man; _man=$(mktemp "${TMPDIR:-/tmp}/notrail-manifest-XXXXXX")
  printf '%s' "alpha9 | script | mock A9 | source=./mocks/mock-pkg!name=alpha9 |
zzz9   | script | mock Z9 | source=./mocks/mock-pkg!name=zzz9   |" > "$_man"
  assert_ok test -n "$(tail -c1 "$_man")" "fixture sanity: manifest has no trailing newline"

  assert_ok $TOOL install "$_man" --host macmini "install runs against no-trailing-newline manifest"
  assert_file_exists "$MOCK_STATE/alpha9" "first (newline-terminated) row installed"
  assert_file_exists "$MOCK_STATE/zzz9" "last (unterminated) row installed - not dropped by read"
  assert_ok grep -q '^zzz9.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "last row's package tracked in the index"

  # Now sync --prune --force against the SAME no-trailing-newline file. zzz9
  # IS declared (it's the last line) so it must survive prune.
  assert_ok $TOOL sync "$_man" --host macmini --prune --force "sync --prune runs against no-trailing-newline manifest"
  assert_file_exists "$MOCK_STATE/zzz9" "last (unterminated) row NOT pruned - still declared"
  assert_ok grep -q '^zzz9.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "last row's package still tracked after sync --prune"
  assert_file_exists "$MOCK_STATE/alpha9" "first row also survives prune"

  rm -f "$_man"
}

test_manifest_optionals() {
  _section_header "P1: optional rows — skipped by default, selectable, always declared (prune-safe)"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")

  # one required row + two optional rows, tagged for THIS platform so the suite
  # is platform-agnostic (see the fixture note at the top of this file).
  local _m; _m=$(mktemp "${TMPDIR:-/tmp}/opt-manifest-XXXXXX")
  {
    printf 'req  | script | required     | source=./mocks/mock-pkg!name=req  | %s\n' "$THIS_OS"
    printf 'opt1 | script | optional one | source=./mocks/mock-pkg!name=opt1 | %s,optional\n' "$THIS_OS"
    printf 'opt2 | script | optional two | source=./mocks/mock-pkg!name=opt2 | %s,optional\n' "$THIS_OS"
  } > "$_m"

  # 1) default: optionals skipped for install; required row installed
  assert_ok $TOOL install "$_m" --host macmini "install without --install-optionals runs"
  assert_file_exists "$MOCK_STATE/req"    "required row installed"
  assert_ok test ! -f "$MOCK_STATE/opt1"  "optional opt1 skipped by default"
  assert_ok test ! -f "$MOCK_STATE/opt2"  "optional opt2 skipped by default"

  # 2) enumerator lists applicable optional rows with descriptions, excludes non-optional
  local _lf; _lf=$(mktemp "${TMPDIR:-/tmp}/opt-list-XXXXXX")
  $TOOL __manifest-optionals "$_m" --host macmini > "$_lf" 2>/dev/null
  assert_ok   grep -q '^opt1|optional one' "$_lf" "enumerator lists opt1 with desc"
  assert_ok   grep -q '^opt2|optional two' "$_lf" "enumerator lists opt2 with desc"
  assert_fail grep -q '^req|' "$_lf" "enumerator excludes the non-optional row"

  # 3) --install-optionals=opt1 installs only that one (csv subset)
  assert_ok $TOOL install "$_m" --host macmini --install-optionals=opt1 "install with --install-optionals=opt1"
  assert_file_exists "$MOCK_STATE/opt1"   "opt1 installed by name"
  assert_ok test ! -f "$MOCK_STATE/opt2"  "opt2 still skipped (not in the csv)"

  # 4) --install-optionals=all installs the remainder
  assert_ok $TOOL install "$_m" --host macmini --install-optionals=all "install with --install-optionals=all"
  assert_file_exists "$MOCK_STATE/opt2"   "opt2 installed under =all"

  # 5) prune protection: an installed optional is STILL declared, so a plain
  #    sync --prune (optionals not selected this run) must not remove it.
  assert_ok $TOOL sync "$_m" --host macmini --prune --force "sync --prune with optionals unselected"
  assert_file_exists "$MOCK_STATE/opt1"   "installed optional opt1 not pruned (still declared)"
  assert_file_exists "$MOCK_STATE/opt2"   "installed optional opt2 not pruned (still declared)"
  assert_ok grep -q '^opt2.manager=' "$PKGMAN_CONFIG_DIR/index/package.core.cfg" "opt2 still tracked after prune"

  rm -f "$_m" "$_lf"
}

test_manifest_upgrade() {
  _section_header "P1: manifest upgrade (per-handler update, manifest-scoped + hold-aware)"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")

  # install manifest: a plain row + a HELD (coupled) row. hold= must NOT reach the handler (core metadata).
  local _mi; _mi=$(mktemp "${TMPDIR:-/tmp}/upg-install-XXXXXX")
  printf 'alpha | script | mock A    | source=%s/mocks/mock-pkg!name=alpha            | \n' "$PWD" >  "$_mi"
  printf 'held1 | script | mock held | source=%s/mocks/mock-pkg!name=held1!hold=coupled | \n' "$PWD" >> "$_mi"
  assert_ok $TOOL install "$_mi" --host macmini "seed install (alpha + held1)"
  assert_file_exists "$MOCK_STATE/alpha" "alpha installed"
  assert_file_exists "$MOCK_STATE/held1" "held1 installed (hold= did not break install — filtered from handler kwargs)"

  # upgrade manifest = install rows + a declared-but-never-installed row (ghost)
  local _mu; _mu=$(mktemp "${TMPDIR:-/tmp}/upg-XXXXXX")
  cat "$_mi" > "$_mu"
  printf 'ghost | script | mock ghost | source=%s/mocks/mock-pkg!name=ghost | \n' "$PWD" >> "$_mu"

  local out; out=$($TOOL upgrade "$_mu" --host macmini 2>&1)
  assert_ok $TOOL upgrade "$_mu" --host macmini "upgrade exits 0"
  assert_contains "$out" "mock updated alpha" "installed row upgraded via the handler's update op"
  assert_contains "$out" "held: held1" "held/coupled row surfaced"
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c 'mock updated held1' || true)" "held row was NOT upgraded (skipped, upgrade deliberately)"
  assert_contains "$out" "1 upgraded" "summary counts the one real upgrade"
  assert_contains "$out" "1 held" "summary counts the held row"
  assert_contains "$out" "1 not-installed" "declared-but-missing ghost row skipped (that's an install job)"

  # --dry-run plans, mutates nothing (the [DRY RUN] marker + no handler call)
  local dout; dout=$($TOOL --dry-run upgrade "$_mu" --host macmini 2>&1)
  assert_contains "$dout" "[DRY RUN] pkglib.script.update alpha" "dry-run plans the per-handler upgrade"
  assert_eq 0 "$(printf '%s\n' "$dout" | grep -c 'mock updated alpha' || true)" "dry-run ran no real upgrade"

  # guardrails: --host required for manifest mode; a bare (non-file) arg is rejected with guidance
  assert_fail $TOOL upgrade "$_mu" "manifest upgrade without --host fails"
  assert_fail $TOOL upgrade not-a-file --host macmini "bare-name upgrade fails (points to: update <name>)"

  rm -f "$_mi" "$_mu"
}

test_manifest_upgrade_only() {
  _section_header "P1: upgrade --only=<csv> (targeted CVE response; named row overrides its hold)"
  setup_cfg
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")

  local _m; _m=$(mktemp "${TMPDIR:-/tmp}/only-XXXXXX")
  printf 'one   | script | mock 1    | source=%s/mocks/mock-pkg!name=one              | \n' "$PWD" >  "$_m"
  printf 'two   | script | mock 2    | source=%s/mocks/mock-pkg!name=two              | \n' "$PWD" >> "$_m"
  printf 'held1 | script | mock held | source=%s/mocks/mock-pkg!name=held1!hold=coupled | \n' "$PWD" >> "$_m"
  assert_ok $TOOL install "$_m" --host macmini "seed install (one, two, held1)"

  # targeted: only 'one' is touched; 'two' is out of scope
  local out; out=$($TOOL upgrade "$_m" --host macmini --only=one 2>&1)
  assert_contains "$out" "mock updated one" "named row upgraded"
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c 'mock updated two' || true)" "unnamed row NOT touched (scoped)"
  assert_contains "$out" "out of --only scope" "summary reports the out-of-scope count"

  # csv form takes several; --only <v> (space form) parses too
  out=$($TOOL upgrade "$_m" --host macmini --only=one,two 2>&1)
  assert_contains "$out" "mock updated one" "csv: first name upgraded"
  assert_contains "$out" "mock updated two" "csv: second name upgraded"
  out=$($TOOL upgrade "$_m" --host macmini --only two 2>&1)
  assert_contains "$out" "mock updated two" "space-separated --only <v> form parses"

  # naming a HELD row overrides its hold (that IS the deliberate act a hold asks for)
  out=$($TOOL upgrade "$_m" --host macmini --only=held1 2>&1)
  assert_contains "$out" "explicitly named on --only" "held row named on --only is upgraded anyway"
  assert_contains "$out" "mock updated held1" "held row actually upgraded when named"
  # ...but an unscoped run still skips it
  out=$($TOOL upgrade "$_m" --host macmini 2>&1)
  assert_contains "$out" "upgrade deliberately (skipped)" "unscoped run still honors the hold"

  # a typo'd name must warn, not silently no-op ("I patched it" when nothing happened is dangerous)
  out=$($TOOL upgrade "$_m" --host macmini --only=nosuchpkg 2>&1)
  assert_contains "$out" "matched no upgradable row" "unmatched --only warns loudly"
  # --only requires a value
  assert_fail $TOOL upgrade "$_m" --host macmini --only "--only with no value fails"

  rm -f "$_m"
}

test_upgrade_deps_honors_hold() {
  _section_header "P1: upgrade-deps — a hold= row survives the dependency sweep too (live-found)"
  setup_cfg
  # shellcheck disable=SC1091
  source ./pkglib

  # THE BUG: `upgrade` skips a held row, but `upgrade-deps` shelled out to a BARE `brew upgrade`,
  # which cannot express an exception — so the dependency tier swept the very row the hold protects.
  # Live cost: a coupled terminal multiplexer upgraded out from under its dependants mid-session.
  local _mh; _mh=$(mktemp "${TMPDIR:-/tmp}/deps-hold-XXXXXX")
  printf 'plain  | brew | p |                      | \n' >  "$_mh"
  printf 'couple | brew | c | hold=coupled:a+b     | \n' >> "$_mh"
  local out; out=$($TOOL --dry-run upgrade-deps "$_mh" --host macmini 2>&1)
  assert_contains "$out" "--exclude=couple" "an unscoped sweep excludes the held row"
  assert_contains "$out" "excluded from the sweep (couple)" "the exclusion names the held row, not silently"
  assert_contains "$out" "as a DEPENDENT" "states the honest limit: exclusion removes the sweep, not the graph"

  # hold=false/no/0 is an explicit NOT-held and must not be excluded
  local _mf; _mf=$(mktemp "${TMPDIR:-/tmp}/deps-nohold-XXXXXX")
  printf 'plain | brew | p | hold=false | \n' > "$_mf"
  out=$($TOOL --dry-run upgrade-deps "$_mf" --host macmini 2>&1)
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c -- '--exclude=' || true)" "hold=false is not a hold"

  # no held rows at all => no --exclude, i.e. the previous behaviour is untouched
  local _mn; _mn=$(mktemp "${TMPDIR:-/tmp}/deps-none-XXXXXX")
  printf 'plain | brew | p | | \n' > "$_mn"
  out=$($TOOL --dry-run upgrade-deps "$_mn" --host macmini 2>&1)
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c -- '--exclude=' || true)" "no holds => no exclusion argument"

  # a row held but filtered out by TAGS is not this host's hold, so it must not be excluded here
  local _mt; _mt=$(mktemp "${TMPDIR:-/tmp}/deps-tag-XXXXXX")
  printf 'plain  | brew | p |                  | \n' >  "$_mt"
  printf 'elsewr | brew | e | hold=coupled:x   | otherhost\n' >> "$_mt"
  out=$($TOOL --dry-run upgrade-deps "$_mt" --host macmini 2>&1)
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c -- '--exclude=elsewr' || true)" "a hold on another host's row is not excluded here"

  # TARGETED runs are already deliberate: naming dependencies must not acquire an exclusion
  out=$($TOOL --dry-run upgrade-deps "$_mh" --host macmini --only=openssl 2>&1)
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c -- '--exclude=' || true)" "--only is deliberate; no exclusion is injected"
  assert_contains "$out" "openssl" "the named dependency still passes through"

  # the filter itself: exact-name matching, no substring false positives
  assert_eq "ab" "$(printf 'ab\n' | _pkglib.filter_excluded 'a')" "a is not a prefix-match for ab"
  assert_eq "" "$(printf 'a\n' | _pkglib.filter_excluded 'a')" "an exact name is dropped"
  assert_eq "a" "$(printf 'a\n' | _pkglib.filter_excluded '')" "an empty csv drops nothing"
  assert_eq "b" "$(printf 'a\nb\nc\n' | _pkglib.filter_excluded 'a,c')" "every csv entry is honoured"

  rm -f "$_mh" "$_mf" "$_mn" "$_mt"
}

test_upgrade_deps() {
  _section_header "P1: upgrade-deps — dependency tier (optional per-manager capability, honest no-ops)"
  setup_cfg
  # shellcheck disable=SC1091
  source ./pkglib
  # the capability predicate is the contract: only system package managers have a dependency tier
  assert_ok pkglib.common.has_dep_tier brew "brew has a dependency tier"
  assert_ok pkglib.common.has_dep_tier apt  "apt has a dependency tier"
  assert_ok pkglib.common.has_dep_tier dnf  "dnf has a dependency tier"
  for _m in npm pipx cargo go mas cask github download dmg script; do
    assert_fail pkglib.common.has_dep_tier "$_m" "$_m has NO dependency tier (deps vendored / self-contained)"
  done

  # a script-handler-only manifest => no manager with a dep tier => honest no-op, still exit 0
  export MOCK_STATE; MOCK_STATE=$(mktemp -d "${TMPDIR:-/tmp}/mock-XXXXXX")
  local _m2; _m2=$(mktemp "${TMPDIR:-/tmp}/deps-XXXXXX")
  printf 'one | script | mock 1 | source=%s/mocks/mock-pkg!name=one | \n' "$PWD" > "$_m2"
  local out; out=$($TOOL upgrade-deps "$_m2" --host macmini 2>&1)
  assert_ok $TOOL upgrade-deps "$_m2" --host macmini "upgrade-deps exits 0 with no dep-tier manager"
  assert_contains "$out" "no dependency tier" "reports the honest no-op rather than pretending"
  assert_contains "$out" "0 manager(s) upgraded" "nothing was upgraded"

  # a brew row => brew acts; --dry-run plans the per-manager call without running it
  local _m3; _m3=$(mktemp "${TMPDIR:-/tmp}/deps2-XXXXXX")
  printf 'somepkg | brew | b | | \n' > "$_m3"
  out=$($TOOL --dry-run upgrade-deps "$_m3" --host macmini 2>&1)
  assert_contains "$out" "pkglib.brew.upgrade_deps" "dry-run plans the brew dependency upgrade"
  assert_contains "$out" "1 manager(s)" "the dep-tier manager is counted"
  assert_contains "$out" "NOT manifest-scoped" "surfaces that the dep tier is coarser (manager resolves its own graph)"
  # --only names are dependency names passed straight through (they are undeclared by definition)
  out=$($TOOL --dry-run upgrade-deps "$_m3" --host macmini --only=openssl,ca-certificates 2>&1)
  assert_contains "$out" "openssl ca-certificates" "targeted dep names passed through (space-joined for display)"
  # guardrails
  assert_fail $TOOL upgrade-deps "$_m3" "upgrade-deps without --host fails"
  assert_fail $TOOL upgrade-deps not-a-file --host macmini "upgrade-deps without a manifest fails"

  rm -f "$_m2" "$_m3"
}

test_adopt() {
  _section_header "P1: adopt — reverse-sync installed packages into manifest rows"
  setup_cfg
  # shellcheck disable=SC1091
  source ./pkglib
  # enumeration is an optional capability: artifact handlers cannot answer "what did you install?"
  assert_ok pkglib.common.can_list_installed brew "brew can enumerate installed packages"
  assert_ok pkglib.common.can_list_installed mas  "mas can enumerate"
  for _m in github download dmg script cargo go; do
    assert_fail pkglib.common.can_list_installed "$_m" "$_m cannot enumerate (no reliable inventory)"
  done

  # fake brew: 'leaves' (TOP-LEVEL only) is what adopt must consume - never the full formula list
  local _fake; _fake=$(mktemp -d "${TMPDIR:-/tmp}/fakebin-XXXXXX")
  cat > "$_fake/brew" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "leaves")           printf 'declared-pkg\nstray-pkg\n' ;;
  "list --cask")      printf 'stray-cask\n' ;;
  "list --formula")   printf 'declared-pkg\nstray-pkg\nsome-dependency\n' ;;
esac
exit 0
EOF
  chmod +x "$_fake/brew"
  # HERMETIC: shadow every OTHER enumerable manager's tool with a silent no-op. Without this the suite
  # inherits the host's real inventory — on the ubuntu CI lane `apt-mark showmanual` alone contributed
  # 251 rows, and on macOS mas/npm/pipx did the same. Only the fake brew may produce rows here.
  local _t
  for _t in mas pipx npm apt-mark dnf; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$_fake/$_t"; chmod +x "$_fake/$_t"
  done

  local _m; _m=$(mktemp "${TMPDIR:-/tmp}/adopt-XXXXXX")
  printf '# comment row\ndeclared-pkg | brew | already there | | mac\n' > "$_m"

  local out; out=$(PATH="$_fake:/usr/bin:/bin" $TOOL adopt "$_m" --all 2>&1)
  assert_contains "$out" "stray-pkg" "undeclared installed package is emitted"
  assert_contains "$out" "stray-cask" "undeclared cask is emitted with its handler"
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c '^declared-pkg' || true)" "already-declared package is NOT re-emitted"
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c 'some-dependency' || true)" "DEPENDENCY not offered (only top-level: leaves, not list --formula)"
  assert_contains "$out" "already declared" "summary reports the skipped count"
  # emitted row is a valid manifest row: name|handler|desc|params|tags, and cask carries source=
  assert_contains "$out" "| cask |" "cask row names the cask handler"
  assert_contains "$out" "source=stray-cask" "cask row carries source="

  # csv/single selection + --tags stamping
  out=$(PATH="$_fake:/usr/bin:/bin" $TOOL adopt "$_m" stray-pkg --tags=mac,laptop 2>&1)
  assert_contains "$out" "stray-pkg" "named package emitted"
  assert_contains "$out" "mac,laptop" "--tags stamps the emitted row"
  assert_eq 0 "$(printf '%s\n' "$out" | grep -c 'stray-cask' || true)" "unnamed package not emitted when a name is given"

  # a name that is installed nowhere warns (typo guard), and no-args is a usage error
  out=$(PATH="$_fake:/usr/bin:/bin" $TOOL adopt "$_m" nosuchthing 2>&1)
  assert_contains "$out" "not installed by any manager" "unknown name warns rather than silently emitting nothing"
  assert_fail env PATH="$_fake:$PATH" $TOOL adopt "$_m" "adopt with neither a name nor --all fails"
  assert_fail $TOOL adopt not-a-file --all "adopt without a manifest fails"

  # stdout must stay a clean appendable stream: counters go to stderr
  local rows; rows=$(PATH="$_fake:/usr/bin:/bin" $TOOL adopt "$_m" --all 2>/dev/null)
  assert_eq 0 "$(printf '%s\n' "$rows" | grep -c 'adopt:' || true)" "stdout carries only rows (summary is on stderr)"
  assert_eq 2 "$(printf '%s\n' "$rows" | grep -c '|' || true)" "stdout is exactly the two undeclared rows"

  rm -rf "$_fake"; rm -f "$_m"
}

_test_runner
