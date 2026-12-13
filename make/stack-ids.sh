#!/usr/bin/env bash
# Derive every bundle stack's path and id from source, with no calls to
# Terramate. Shared verbatim by terramate-eks-hubspoke and
# terramate-db-workload-identity; each repo's id rule is in make/stack-ids.conf.
#
# Why: outputs-sharing needs the producer's id as `from_stack_id`, and a bundle
# can neither set a stack's id nor read a sibling's (terramate-io/terramate
# #2366, #2282). So the id is a function of the stack path, written into
# stack.tm.hcl before Terramate would mint a UUID (make/create-stacks.sh), and
# bundles rebuild the same string inline.
#
# For every root _scaffold-*.tm.yml it reads:
#   spec.source                      -> the bundle directory
#   spec.inputs, environments.<env>  -> each env's input values (env wins)
# and from that bundle's *.tm.hcl:
#   input "<x>" { default = ... }    -> defaults for inputs the scaffold omits
#   define bundle stack "<label>"    -> its metadata.path template and condition
# then fills ${bundle.environment.id} and ${bundle.input.<x>.value} into each
# path. Only scalar inputs can appear in a path; anything else is an error.
#
# The id: drop the leading "/", apply ID_RULES (sed -E expressions from
# make/stack-ids.conf) in order, then "/" -> "-". Two stacks with the same id
# are an error.
#
# Usage:
#   make/stack-ids.sh list     # "<id> <path>" per stack (default)
#   make/stack-ids.sh envs     # "<scaffold> <bundle> <env>..." per scaffold
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

ID_RULES=()
# shellcheck source=/dev/null
source make/stack-ids.conf

die() { echo "stack-ids: $*" >&2; exit 1; }

id_for() { # <stack path>
  local p="${1#/}" r
  for r in "${ID_RULES[@]}"; do p="$(sed -E "$r" <<<"$p")"; done
  printf '%s' "${p//\//-}"
}

scaffolds() { ls -1 _scaffold-*.tm.yml 2>/dev/null | sort; }

bundle_of() { # <scaffold> -> spec.source
  awk '/^[[:space:]]*source:[[:space:]]*/ {
    sub(/^[[:space:]]*source:[[:space:]]*/, ""); sub(/[[:space:]]+#.*$/, ""); gsub(/["\x27]/, ""); print; exit
  }' "$1"
}

envs_of() { # <scaffold> -> environment ids, one per line
  awk '
    /^environments:[[:space:]]*$/ { inenv = 1; next }
    inenv && /^[^[:space:]#]/     { inenv = 0 }
    # block style ("  dev:") and flow style ("  dev: { inputs: {...} }")
    inenv && /^  [A-Za-z0-9_-]+:/ {
      key = $0; sub(/^[[:space:]]+/, "", key); sub(/:.*$/, "", key); print key
    }
  ' "$1"
}

# Shared awk helpers: scalar values only; lists and maps are skipped.
AWK_LIB='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function ind(s)  { match(s, /^ */); return RLENGTH }
function nocomment(s) { sub(/[ \t]+#.*$/, "", s); return s }
function scalar(v) {
  v = trim(nocomment(v))
  if (v == "" || v ~ /^[\[{|>]/) return SKIP
  if (v ~ /^".*"$/ || v ~ /^\x27.*\x27$/) v = substr(v, 2, length(v) - 2)
  return v
}
'

# defaults_of <bundle dir> -> "<input>\t<default>" for scalar defaults
defaults_of() {
  awk -v SKIP=$'\001' "$AWK_LIB"'
    /^[ \t]*input[ \t]+"[^"]+"[ \t]*\{/ {
      cur = $0; sub(/^[ \t]*input[ \t]+"/, "", cur); sub(/".*/, "", cur); depth = ind($0); next
    }
    cur != "" && /^[ \t]*\}/ && ind($0) == depth { cur = ""; next }
    cur != "" && /^[ \t]*default[ \t]*=/ {
      v = $0; sub(/^[ \t]*default[ \t]*=/, "", v); v = scalar(v)
      if (v != SKIP) print cur "\t" v
    }
  ' "$1"/*.tm.hcl
}

# inputs_of <scaffold> <env> -> "<input>\t<value>", spec.inputs then the env's
# (later lines win). Block and one-line flow style ({ a: b, c: d }).
inputs_of() {
  awk -v SKIP=$'\001' -v env="$2" "$AWK_LIB"'
    function kv(s,   k, v) {
      k = s; sub(/:.*/, "", k); k = trim(k); gsub(/["\x27]/, "", k)
      v = s; sub(/^[^:]*:/, "", v); v = scalar(v)
      if (v != SKIP) print k "\t" v
    }
    function flow(s,   i, c, d, part) { # "{ a: b, c: [x, y] }" -> kv per top-level pair
      s = trim(nocomment(s)); if (s !~ /^\{.*\}$/) return
      s = substr(s, 2, length(s) - 2); d = 0; part = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c ~ /[\[{]/) d++
        if (c ~ /[\]}]/) d--
        if (c == "," && d == 0) { if (trim(part) != "") kv(part); part = ""; continue }
        part = part c
      }
      if (trim(part) != "") kv(part)
    }
    /^[ \t]*(#|$)/ { next }
    {
      i = ind($0); body = trim($0)
      if (i == 0) { sect = body; sub(/:.*/, "", sect); blk = 0; next }
      if (sect == "spec") {
        if (i == 2) {
          blk = 0
          if (body ~ /^inputs:/) { rest = body; sub(/^inputs:/, "", rest)
            if (trim(nocomment(rest)) ~ /^\{/) flow(rest); else { blk = 1; kid = -1; base = 2 } }
          next
        }
      } else if (sect == "environments") {
        if (i == 2) {
          blk = 0; cur = body; sub(/:.*/, "", cur)
          rest = body; sub(/^[^:]*:/, "", rest); rest = trim(nocomment(rest))
          if (cur == env && rest ~ /^\{[ \t]*inputs:/) {
            sub(/^\{[ \t]*inputs:/, "", rest); sub(/\}[ \t]*$/, "", rest); flow(rest)
          }
          next
        }
        if (cur != env) next
        if (i == 4) {
          blk = 0
          if (body ~ /^inputs:/) { rest = body; sub(/^inputs:/, "", rest)
            if (trim(nocomment(rest)) ~ /^\{/) flow(rest); else { blk = 1; kid = -1; base = 4 } }
          next
        }
      } else next
      if (blk && i > base) { if (kid < 0) kid = i; if (i == kid) kv(body) }
    }
  ' "$1"
}

# stacks_of <bundle dir> -> "<label>\t<path template>\t<condition>" per bundle stack
stacks_of() {
  awk "$AWK_LIB"'
    /^define[ \t]+bundle[ \t]+stack[ \t]/ {
      label = $0; sub(/^[^"]*"/, "", label); sub(/".*/, "", label); path = ""; cond = ""; inst = 1; next
    }
    inst && /^  condition[ \t]*=/ { cond = $0; sub(/^[^=]*=[ \t]*/, "", cond); cond = trim(nocomment(cond)) }
    inst && path == "" && /^[ \t]*path[ \t]*=/ { path = $0; sub(/^[^=]*=[ \t]*/, "", path); gsub(/"/, "", path); path = trim(path) }
    inst && /^\}/ { print label "\t" path "\t" cond; inst = 0 }
  ' "$1"/*.tm.hcl
}

cmd_envs() {
  local f
  for f in $(scaffolds); do
    printf '%s %s %s\n' "$f" "$(bundle_of "$f")" "$(envs_of "$f" | tr '\n' ' ')"
  done
}

cmd_list() {
  local f bundle env label tmpl cond k v path name op want have
  local -A seen=() in=()
  for f in $(scaffolds); do
    bundle="$(bundle_of "$f")"; bundle="${bundle#/}"
    [[ -d $bundle ]] || die "$f points at missing bundle /$bundle"
    for env in $(envs_of "$f"); do
      in=()
      while IFS=$'\t' read -r k v; do [[ -n $k ]] && in[$k]=$v; done < <(defaults_of "$bundle"; inputs_of "$f" "$env")
      while IFS=$'\t' read -r label tmpl cond; do
        [[ -n $tmpl ]] || die "$bundle: stack \"$label\" has no metadata.path"
        if [[ -n $cond ]]; then # bundle.input.<x>.value [==|!= "<v>"], or a bare/negated bool input
          if [[ $cond =~ ^bundle\.input\.([A-Za-z0-9_]+)\.value[[:space:]]*(==|!=)[[:space:]]*\"([^\"]*)\"$ ]]; then
            name=${BASH_REMATCH[1]} op=${BASH_REMATCH[2]} want=${BASH_REMATCH[3]}
            [[ -v in[$name] ]] || die "$f/$env: condition of \"$label\" uses unset input $name"
            have=${in[$name]}
            if [[ $op == "==" ]]; then [[ $have == "$want" ]] || continue; else [[ $have != "$want" ]] || continue; fi
          elif [[ $cond =~ ^(!?)bundle\.input\.([A-Za-z0-9_]+)\.value$ ]]; then
            name=${BASH_REMATCH[2]} op=${BASH_REMATCH[1]}
            [[ -v in[$name] ]] || die "$f/$env: condition of \"$label\" uses unset input $name"
            have=${in[$name]}
            if [[ -n $op ]]; then [[ $have == false ]] || continue; else [[ $have == true ]] || continue; fi
          else
            die "$bundle: stack \"$label\" condition too complex to evaluate here: $cond"
          fi
        fi
        path="${tmpl//\$\{bundle.environment.id\}/$env}"
        while [[ $path =~ \$\{bundle\.input\.([A-Za-z0-9_]+)\.value\} ]]; do
          name=${BASH_REMATCH[1]}
          [[ -v in[$name] ]] || die "$f/$env: path of \"$label\" uses input $name, which has no scalar value"
          path="${path//\$\{bundle.input.$name.value\}/${in[$name]}}"
        done
        [[ $path != *'${'* ]] || die "$f/$env: cannot resolve path of \"$label\": $path"
        k="$(id_for "$path")"
        [[ -z ${seen[$k]:-} ]] || die "id $k is derived for both ${seen[$k]} and $path"
        seen[$k]=$path
        printf '%s %s\n' "$k" "$path"
      done < <(stacks_of "$bundle")
    done
  done
}

case "${1:-list}" in
  list) cmd_list ;;
  envs) cmd_envs ;;
  *)    echo "usage: ${BASH_SOURCE[0]##*/} [list|envs]" >&2; exit 2 ;;
esac
