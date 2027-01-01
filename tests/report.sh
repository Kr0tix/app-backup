#!/usr/bin/env bash
# Puts the results of all machines of one run together. Silence is a failure: a machine without a result, or a test that no machine has reported.
#   report.sh <folder with a file "<version>.<group>.txt" from each machine> [<message of the commit>]    the message can make it a try, see the workflow
set -euo pipefail

results=$1
message=${2:-}
missing=()
minutes=0
all=()
part() { # <file with the tests> <what the message asks for: "", a version or "all", then perhaps tests> <groups> <version> ...
  local version group test file tests groups ask
  mapfile -t tests < <(sed -nE 's/^([A-Z][0-9]+)\(\) \{.*/\1/p' "$(dirname "$0")/$1")
  [ "${#tests[@]}" -gt 0 ]
  read -ra ask <<< "$2"
  read -ra groups <<< "$3"
  shift 3
  if [ "${#ask[@]}" -gt 0 ]; then
    echo "ONLY A TRY: ${ask[*]}"
    case ${ask[0]} in all) ;; [0-9][0-9].04) set -- "ubuntu-${ask[0]}" ;; *) set -- "${ask[0]}" ;; esac
  fi
  if [ "${#ask[@]}" -gt 1 ]; then groups=(try) tests=("${ask[@]:1}"); fi
  for version; do
    for group in "${groups[@]}"; do
      all+=("$version.$group")
      file=$results/$version.$group.txt
      if ! [ -s "$file" ]; then missing+=("NO RESULT $version $group"); continue; fi
      minutes=$((minutes + $(sed -n 's/^minutes //p' "$file")))
    done
    for test in "${tests[@]}"; do
      cat "$results/$version".?*.txt 2> /dev/null | grep -E "^$test (OK|FAILED) " > /dev/null || missing+=("NOT RUN $version $test")
    done
  done
  echo "${#tests[@]} tests on $*"
}

try=$(sed -nE 's/^(try|one)=//p' <<< "$message" | head -n 1)
logs=$(sed -n 's/^logs=//p' <<< "$message" | head -n 1)
if [ -z "$logs" ] || [ -n "$try" ]; then part run.sh "$try" "a b c d e" 29.3.1 29.5.2 29.10.1; fi # versions of Docker
if [ -z "$try" ] || [ -n "$logs" ]; then part node-logs.sh "$logs" "logs move back" ubuntu-22.04 ubuntu-24.04; fi
[ "${#missing[@]}" = 0 ] || printf '%s\n' "${missing[@]}"
grep -hE '^[A-Z][0-9]+ FAILED ' "$results"/*.txt || true
echo "$minutes machine minutes"
for name in "${all[@]}"; do
  printf '\n===== %s\n' "$name"
  cat "$results/$name.install.txt" 2> /dev/null || true # only there if Docker could not be installed at once
  cat "$results/$name.txt" 2> /dev/null || echo "NO RESULT"
done
[ "${#missing[@]}" = 0 ]
