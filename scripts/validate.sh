#!/usr/bin/env bash
# Validate lvwall/ with the exact validator the community-plugins CI uses.
#   scripts/validate.sh            # fetch the pinned validator from GitHub
#   VALIDATOR_REF=<sha> scripts/validate.sh
set -euo pipefail

# Pin used by noctalia-dev/community-plugins/.github/workflows/validate-plugins.yml
VALIDATOR_REF="${VALIDATOR_REF:-99a892dc9cb3490634412701c45acd024fe0383b}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git -C "$work" init -q validator
git -C "$work/validator" fetch -q --depth 1 https://github.com/noctalia-dev/official-plugins.git "$VALIDATOR_REF"
git -C "$work/validator" checkout -q --detach FETCH_HEAD
validator="$work/validator/.github/actions/validate-plugins"

python3 -m venv "$work/venv"
"$work/venv/bin/pip" install -q -r "$validator/requirements.txt"

# Validate a root that contains only the plugin directory, like the store repo.
mkdir -p "$work/root"
cp -r "$REPO_ROOT/lvwall" "$work/root/lvwall"
"$work/venv/bin/python" "$validator/validate-plugins.py" --profile community --root "$work/root"
