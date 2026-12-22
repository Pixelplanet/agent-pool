#!/usr/bin/env bash
# Refresh agy.pin from Google's updater manifest (the one the official install.sh reads), after
# validating it. A new pin changes the COPY layer of agy-mixin.dockerfile, so the next kit build
# installs the new agy instead of reusing a cached layer.
#
#   update-pin.sh            fetch the manifest, validate, rewrite agy.pin (prints old -> new)
#   update-pin.sh --check    only validate the committed agy.pin (no network)
#   update-pin.sh --manifest FILE   read the manifest from FILE instead of the network (tests, offline)
#   update-pin.sh --pin FILE        use another pin file
#
# Needs bash, curl and jq. Linux/amd64 only (manifests/linux_amd64.json), like the kit.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN="$HERE/agy.pin"
MANIFEST_URL="https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json"
manifest_file="" check=0

while (($#)); do
  case $1 in
    --check) check=1; shift;;
    --manifest) manifest_file=${2:?--manifest needs a file}; shift 2;;
    --pin) PIN=${2:?--pin needs a file}; shift 2;;
    -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "update-pin.sh: unknown argument: $1" >&2; exit 2;;
  esac
done

# The same rules agy-mixin.dockerfile applies at build time.
valid_version() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
valid_url()     { [[ $1 =~ ^https://storage\.googleapis\.com/[A-Za-z0-9._~/+%-]+$ ]]; }
valid_sha512()  { [[ $1 =~ ^[0-9a-f]{128}$ ]]; }
validate() {   # VERSION URL SHA512 -> 0 if all three are well-formed, else says which is not
  local bad=0
  valid_version "$1" || { echo "update-pin.sh: version is not x.y.z: '$1'" >&2; bad=1; }
  valid_url "$2"     || { echo "update-pin.sh: url is not https://storage.googleapis.com/...: '$2'" >&2; bad=1; }
  valid_sha512 "$3"  || { echo "update-pin.sh: sha512 is not 128 lowercase hex characters: '$3'" >&2; bad=1; }
  return $bad
}
pin_get() { sed -n "s/^$1=//p" "$PIN" 2>/dev/null | head -n1; }

if ((check)); then
  [[ -f "$PIN" ]] || { echo "update-pin.sh: no pin file: $PIN" >&2; exit 1; }
  validate "$(pin_get AGY_VERSION)" "$(pin_get AGY_URL)" "$(pin_get AGY_SHA512)" || exit 1
  echo "agy.pin ok: $(pin_get AGY_VERSION)"
  exit 0
fi

command -v jq >/dev/null || { echo "update-pin.sh: jq is required" >&2; exit 1; }
if [[ -n "$manifest_file" ]]; then
  manifest=$(cat "$manifest_file")
else
  command -v curl >/dev/null || { echo "update-pin.sh: curl is required" >&2; exit 1; }
  manifest=$(curl --proto '=https' --max-redirs 0 --connect-timeout 10 --max-time 30 --max-filesize 65536 -fsSL "$MANIFEST_URL") \
    || { echo "update-pin.sh: could not fetch $MANIFEST_URL (the pin is unchanged)" >&2; exit 1; }
fi
# Every field must be a string: a number, null or object is a malformed manifest, not a pin.
version=$(jq -er 'select(type == "object") | .version | strings' <<<"$manifest") \
  && url=$(jq -er '.url | strings' <<<"$manifest") \
  && sha=$(jq -er '.sha512 | strings' <<<"$manifest") \
  || { echo "update-pin.sh: the manifest is not {version, url, sha512} strings (the pin is unchanged)" >&2; exit 1; }
validate "$version" "$url" "$sha" || { echo "update-pin.sh: refusing the manifest (the pin is unchanged)" >&2; exit 1; }

old=$(pin_get AGY_VERSION)
tmp=$(mktemp "$PIN.XXXXXX")
trap 'rm -f "$tmp"' EXIT
{
  sed -n '/^#/p;/^$/p' "$PIN" 2>/dev/null
  printf 'AGY_VERSION=%s\nAGY_URL=%s\nAGY_SHA512=%s\n' "$version" "$url" "$sha"
} > "$tmp"
# A pin file without a header (first run) gets one.
grep -q '^#' "$tmp" || sed -i '1i # Pinned Antigravity CLI (agy) release for agy-mixin.dockerfile; rewritten by update-pin.sh.' "$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$PIN"; trap - EXIT
if [[ "$old" == "$version" && "$(pin_get AGY_URL)" == "$url" ]]; then echo "agy.pin unchanged: $version"
else echo "agy.pin: ${old:-none} -> $version"; echo "Rebuild the kit to install it (see README.md, \"Updating agy\")."; fi
