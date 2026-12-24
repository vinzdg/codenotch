#!/bin/bash
# Verify the Homebrew cask manifest, its sync with project.yml and site/,
# Scripts/update-cask.sh behavior, and Makefile release wiring without network.
set -euo pipefail

cd "$(dirname "$0")/.."
cask="Casks/codenotch.rb"
fixture_dir=$(mktemp -d)
trap 'rm -rf "$fixture_dir"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$1"
}

# Check 1: valid Ruby syntax.
ruby -c "$cask" >/dev/null || fail "ruby -c failed for $cask"
pass "cask has valid Ruby syntax"

# Check 2: metadata sync with project.yml.
app_name=$(awk '/^name:/ {print $2; exit}' project.yml)
[[ -n "$app_name" ]] || fail "could not read name from project.yml"
grep -Fq "app \"${app_name}.app\"" "$cask" || fail "cask app stanza does not match project.yml name (${app_name}.app)"

bundle_id=$(awk '/PRODUCT_BUNDLE_IDENTIFIER:/ {print $2; exit}' project.yml)
[[ -n "$bundle_id" ]] || fail "could not read PRODUCT_BUNDLE_IDENTIFIER from project.yml"
grep -Fq "uninstall quit: \"${bundle_id}\"" "$cask" || fail "cask uninstall quit does not match PRODUCT_BUNDLE_IDENTIFIER (${bundle_id})"

expected_url='url "https://github.com/vinzdg/codenotch/releases/download/v#{version}/Codenotch.dmg"'
grep -Fq "$expected_url" "$cask" || fail "cask url stanza does not match expected GitHub Releases URL"

macos_target=$(awk -F'"' '/^[[:space:]]*macOS:/ {print $2; exit}' project.yml)
[[ "$macos_target" == "15.0" ]] || fail "unexpected project.yml macOS deployment target: ${macos_target:-<empty>} (update cask depends_on check)"
grep -Fq 'depends_on macos: :sequoia' "$cask" || fail "cask depends_on macos does not match deployment target 15.0 (:sequoia)"
pass "cask metadata matches project.yml"

# Check 3: release artifact sync with site/.
dmgs=(site/Codenotch-*.dmg)
[[ ${#dmgs[@]} -eq 1 && -f "${dmgs[0]}" ]] || fail "expected exactly one site/Codenotch-*.dmg, found ${#dmgs[@]}"
site_dmg="${dmgs[0]}"
dmg_base=$(basename "$site_dmg")
site_version="${dmg_base#Codenotch-}"
site_version="${site_version%.dmg}"
site_sha=$(shasum -a 256 "$site_dmg" | awk '{print $1}')

cask_version=$(sed -n 's/^  version "\([^"]*\)"$/\1/p' "$cask")
cask_sha=$(sed -n 's/^  sha256 "\([^"]*\)"$/\1/p' "$cask")
appcast_version=$(sed -n 's/.*<sparkle:shortVersionString>\([^<]*\)<\/sparkle:shortVersionString>.*/\1/p' site/appcast.xml | head -1)

[[ "$cask_version" == "$site_version" ]] || fail "cask version ($cask_version) != site dmg version ($site_version)"
[[ "$cask_sha" == "$site_sha" ]] || fail "cask sha256 ($cask_sha) != site dmg sha256 ($site_sha)"
[[ "$appcast_version" == "$site_version" ]] || fail "appcast version ($appcast_version) != site dmg version ($site_version)"
pass "cask version and sha256 match site/ release artifact ($site_version)"

# Check 4: Scripts/update-cask.sh behavior on temp fixture.
cp "$cask" "$fixture_dir/codenotch.rb"
printf 'deterministic-cask-test-dmg\n' > "$fixture_dir/fake.dmg"
fake_sha=$(shasum -a 256 "$fixture_dir/fake.dmg" | awk '{print $1}')

bash Scripts/update-cask.sh 2.0.0 "$fixture_dir/fake.dmg" "$fixture_dir/codenotch.rb" >/dev/null
grep -Fq '  version "2.0.0"' "$fixture_dir/codenotch.rb" || fail "update-cask.sh did not update version"
grep -Fq "  sha256 \"${fake_sha}\"" "$fixture_dir/codenotch.rb" || fail "update-cask.sh did not update sha256"
ruby -c "$fixture_dir/codenotch.rb" >/dev/null || fail "updated fixture cask failed ruby -c"

diff -u \
  <(grep -Ev '^  (version|sha256) "' "$cask") \
  <(grep -Ev '^  (version|sha256) "' "$fixture_dir/codenotch.rb") \
  || fail "update-cask.sh modified lines outside version and sha256"

# Reject v-prefixed version without changing file.
cp "$fixture_dir/codenotch.rb" "$fixture_dir/before.rb"
if bash Scripts/update-cask.sh v2.0.0 "$fixture_dir/fake.dmg" "$fixture_dir/codenotch.rb" 2>/dev/null; then
  fail "update-cask.sh accepted v-prefixed version"
fi
cmp -s "$fixture_dir/before.rb" "$fixture_dir/codenotch.rb" || fail "update-cask.sh modified cask on invalid version"

# Reject missing DMG without changing file.
if bash Scripts/update-cask.sh 2.0.1 "$fixture_dir/does-not-exist.dmg" "$fixture_dir/codenotch.rb" 2>/dev/null; then
  fail "update-cask.sh accepted missing DMG"
fi
cmp -s "$fixture_dir/before.rb" "$fixture_dir/codenotch.rb" || fail "update-cask.sh modified cask on missing DMG"

# Reject malformed cask missing sha256 line without changing file.
grep -v '^  sha256 "' "$cask" > "$fixture_dir/malformed.rb"
cp "$fixture_dir/malformed.rb" "$fixture_dir/malformed.before.rb"
if bash Scripts/update-cask.sh 2.0.1 "$fixture_dir/fake.dmg" "$fixture_dir/malformed.rb" 2>/dev/null; then
  fail "update-cask.sh accepted malformed cask missing sha256"
fi
cmp -s "$fixture_dir/malformed.before.rb" "$fixture_dir/malformed.rb" || fail "update-cask.sh modified malformed cask"
pass "update-cask.sh updates cleanly and rejects invalid inputs"

# Check 5: Makefile wiring via dry-run.
# Override DMG to the temp fixture because `appcast` and `cask` take $(DMG)
# as a file prerequisite rather than the phony `dmg` target.
make_cask_out=$(make -n cask DMG="$fixture_dir/fake.dmg")
[[ "$make_cask_out" == *"Scripts/update-cask.sh"* ]] || fail "make -n cask does not invoke Scripts/update-cask.sh"

make_release_out=$(make -n release DMG="$fixture_dir/fake.dmg")
[[ "$make_release_out" == *"Scripts/update-cask.sh"* ]] || fail "make -n release does not invoke Scripts/update-cask.sh"
pass "Makefile wires cask target into release"
