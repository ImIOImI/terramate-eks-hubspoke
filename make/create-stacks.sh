#!/usr/bin/env bash
# Create (or correct) each stack's stack.tm.hcl with its derived id.
#
# The id is a pure function of the stack path -- see make/stack-ids.sh -- so this
# is idempotent and can run BEFORE the first `terramate generate`. That is the
# whole point: Terramate only mints a random UUID when stack.tm.hcl does not
# already exist, so seeding the file first means the ids are ours, deterministic,
# and knowable to the bundles without any wiring step.
#
# Shared verbatim by terramate-eks-hubspoke and terramate-db-workload-identity.
#
# Usage: make/create-stacks.sh [--check]
#   --check  report what would change and exit 1 if anything would; write nothing.
#            Also fails if a generated from_stack_id names no stack (a bundle's
#            inline id expression drifted from make/stack-ids.conf).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

check_only=0
[[ ${1:-} == --check ]] && check_only=1

uuid_re='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
created=0 corrected=0 ok=0

while read -r id path; do
  dir="${path#/}"
  file="$dir/stack.tm.hcl"

  if [[ -f $file ]]; then
    current="$(sed -n 's/^[[:space:]]*id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -1)"
    if [[ $current == "$id" ]]; then
      ok=$((ok + 1))
      continue
    fi
    if [[ $check_only == 1 ]]; then
      echo "would correct $path: $current -> $id"
      corrected=$((corrected + 1))
      continue
    fi
    # Changing an id changes that stack's S3 state key (stacks/by-id/<id>/...).
    # Harmless before the first apply; orphans existing state after one.
    if [[ $current =~ $uuid_re ]]; then
      echo "correcting $path: minted UUID -> $id (state key changes)"
    else
      echo "correcting $path: $current -> $id (state key changes)"
    fi
    corrected=$((corrected + 1))
  else
    [[ $check_only == 1 ]] && { echo "would create $path with id $id"; created=$((created + 1)); continue; }
    echo "creating $path with id $id"
    created=$((created + 1))
  fi

  mkdir -p "$dir"
  printf 'stack {\n  id = "%s"\n}\n' "$id" > "$file"
done < <(make/stack-ids.sh list)

if [[ $check_only == 1 ]]; then
  # Bundles rebuild producer ids inline for from_stack_id; a typo there is only
  # visible in the generated sharing inputs. Every literal must name a stack.
  known="$(make/stack-ids.sh list | cut -d' ' -f1; find . -name stack.tm.hcl -not -path '*/.terraform/*' -exec sed -n 's/^[[:space:]]*id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' {} +)"
  dangling=0
  while IFS=: read -r file ref; do
    grep -qxF -- "$ref" <<<"$known" && continue
    echo "dangling from_stack_id \"$ref\" in $file" >&2
    dangling=$((dangling + 1))
  done < <(grep -rIo --include='*.tm.hcl' --exclude-dir=.terraform 'from_stack_id *= *"[^"]*"' . | sed -E 's/from_stack_id *= *"([^"]*)"/\1/')
  if (( created + corrected + dangling > 0 )); then
    echo "stack ids are out of date: $created to create, $corrected to correct, $dangling dangling from_stack_id" >&2
    exit 1
  fi
  echo "stack ids up to date ($ok stacks, every from_stack_id resolves)"
  exit 0
fi

echo "stack ids: $created created, $corrected corrected, $ok already correct"
