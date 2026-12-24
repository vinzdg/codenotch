#!/bin/bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 <version> <dmg-path> [cask-path]" >&2
  exit 1
fi

version="$1"
dmg="$2"
cask="${3:-$(dirname "$0")/../Casks/codenotch.rb}"

if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+)+([.-][0-9A-Za-z.-]+)?$ ]]; then
  echo "Invalid version '$version': expected semver without a leading 'v' (e.g. 1.29.0)." >&2
  exit 1
fi

if [[ ! -f "$dmg" || ! -r "$dmg" ]]; then
  echo "DMG not found or not readable: $dmg" >&2
  exit 1
fi

if [[ ! -f "$cask" ]]; then
  echo "Cask file not found: $cask" >&2
  exit 1
fi

sha256=$(shasum -a 256 "$dmg" | awk '{print $1}')
if [[ ! "$sha256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "Failed to compute SHA-256 for $dmg" >&2
  exit 1
fi

tmp=$(mktemp "$(dirname "$cask")/.codenotch.rb.XXXXXX")
trap 'rm -f "$tmp"' EXIT

awk -v ver="$version" -v sha="$sha256" '
  /^  version "[^"]*"$/ {
    print "  version \"" ver "\""
    ver_count++
    next
  }
  /^  sha256 "[^"]*"$/ {
    print "  sha256 \"" sha "\""
    sha_count++
    next
  }
  { print }
  END {
    if (ver_count != 1 || sha_count != 1) {
      print "Expected exactly one version and one sha256 stanza in cask file." > "/dev/stderr"
      exit 1
    }
  }
' "$cask" > "$tmp"

chmod 644 "$tmp"
mv "$tmp" "$cask"
echo "Updated $cask ($version, $sha256)."
