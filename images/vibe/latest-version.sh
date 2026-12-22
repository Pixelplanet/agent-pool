#!/usr/bin/env bash
# Newest stable mistral-vibe release on PyPI that the image can install, printed as x.y.z.
#
#   latest-version.sh                  print the newest one
#   latest-version.sh --check X.Y.Z    exit 0 (and print it) if that release is usable, else 1
#   latest-version.sh --file FILE ...  read the PyPI JSON from FILE instead of the network (offline)
#
# Counts: strictly x.y.z (no rc/dev/post), with a wheel for linux x86_64 that is not yanked (the image
# installs wheels only; a release whose wheels are still being uploaded is picked up by the next run).
# Needs bash, curl and jq.
set -euo pipefail

URL=https://pypi.org/pypi/mistral-vibe/json
file="" check=""
while (($#)); do
  case $1 in
    --file) file=${2:?--file needs a file}; shift 2;;
    --check) check=${2:?--check needs a version}; shift 2;;
    -h|--help) sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "latest-version.sh: unknown argument: $1" >&2; exit 2;;
  esac
done
[[ -z $check || $check =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "latest-version.sh: not a release x.y.z: '$check'" >&2; exit 2; }

if [[ -n $file ]]; then json=$(cat -- "$file")
else json=$(curl -fsSL --retry 3 --max-time 60 "$URL") || { echo "latest-version.sh: could not read $URL" >&2; exit 1; }
fi

usable=$(jq -r '
  .releases | to_entries
  | map(select(.key | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")))
  | map(select(any(.value[]; .packagetype == "bdist_wheel" and .yanked == false
                             and (.filename | test("-(none-any|[^-]*manylinux[^-]*x86_64[^-]*)\\.whl$")))))
  | map(.key) | sort_by(split(".") | map(tonumber)) | .[]' <<<"$json" | tr -d '\r') \
  || { echo "latest-version.sh: unexpected PyPI answer" >&2; exit 1; }
[[ -n $usable ]] || { echo "latest-version.sh: no usable release found" >&2; exit 1; }

if [[ -n $check ]]; then
  grep -qxF -- "$check" <<<"$usable" \
    || { echo "latest-version.sh: mistral-vibe $check is not on PyPI, is yanked or has no linux x86_64 wheel" >&2; exit 1; }
  echo "$check"
else tail -n 1 <<<"$usable"
fi
