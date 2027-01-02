#!/usr/bin/env bash
# Verify that no tracked file in this repository references the private
# planning material behind it.
#
# The rule: this repository is public, and its readers (users, evaluators,
# outside contributors) cannot open the private repositories in which the
# CodeTracer team keeps its specifications, policies and milestone plans.
# A path or link into one of those is a dead end for them (the forge answers
# 404 or 403), and an internal milestone ID tells them nothing.  So code
# comments, docs, CI files and test names never cite those repositories,
# their files or their milestone IDs.  When a comment depends on a rule that
# was written down privately, it states the rule itself, in place, in plain
# words ("the recorder writes CTFS only; it has no JSON output").
#
# What this script reports, one `file:line:text` per offence:
#
#   * repo-name   the name of a private specification, project-management
#                 or policy repository (the `<product>-specs` / `<product>-pm`
#                 repositories of CodeTracer, Metacraft, IsoNim, Vivafolio,
#                 Reprobuild and Turing DB, and the shared policy repository);
#   * milestones  a path to a milestone plan file (an Org file whose name
#                 ends in `.milestones` followed by the `.org` extension);
#   * ci-repo     a link into the private CI repository: a relative path
#                 into its checkout, or a path into its documentation tree
#                 (a functional URI that merely contains that repository's
#                 name, such as a storage endpoint, is not a citation);
#   * spec-file   a private specification cited by its file name alone.
#                 Those documents are named in hyphenated Title Case
#                 (`Word-Word` + `.md`, or + `.milestones` + `.org`), a shape
#                 no public document in this repository uses; a public file
#                 that needs such a name should be named differently instead;
#   * milestone-id  an internal milestone ID: a prefixed one such as
#                 `XX-M<n>`, a bare one such as `M<n>` or `M<n>a`, or any
#                 `XX-<n>`-style ID introduced by the word "milestone".
#
# The patterns are spelled so they cannot match their own source text (a
# regex metacharacter sits where the offending text would continue), so the
# script scans itself like every other file instead of excluding itself.
#
# Controls: before the real scan, the script plants, in a throw-away git
# repository, one offence for every alternative of every class (each in a
# file of its own) and asserts that its class reports each of them, so a
# broken pattern, a broken alternative or a `git grep` that matches nothing
# cannot make the check pass vacuously.  It also plants text that resembles
# an offence but is not one (a storage endpoint, this repository's own
# documents) and asserts that no class reports it, so a pattern cannot be
# widened into flagging legitimate text unnoticed.
#
# Usage: tests/verify-no-private-spec-references.sh [ROOT]
#   ROOT defaults to the repository that contains this script.
#
# Wire-up: `just lint` and `just test` both run this script
# (`just verify-no-private-spec-references`).
#
# Exit codes:
#   0  no offence found
#   1  at least one offence found (each is printed), or the positive control
#      failed
#   2  usage error

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -gt 1 ]]; then
  echo "usage: $0 [ROOT]" >&2
  exit 2
fi
ROOT="${1:-${DEFAULT_ROOT}}"
if ! git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "ERROR: ${ROOT} is not a git work tree" >&2
  exit 2
fi

# Pattern classes, as PCRE for `git grep -P`.  Each is written so that its
# own text does not match it (see the header).
declare -A PATTERNS=(
  [repo-name]='\b(?:(?:codetracer|metacraft|isonim|vivafolio|reprobuild|turing-db)-(?:specs|pm)|metacraft-dev-guideline[s])\b'
  [milestones]='\.milestones\.org\b'
  [ci-repo]='\.\./codetracer-ci\b|codetracer-ci/(?:rewrite-docs|docs)/'
  [spec-file]='\b[A-Z][A-Za-z0-9]+(?:-[A-Z][A-Za-z0-9]*)+(?:\.milestones)?\.(?:md|org)\b'
  [milestone-id]='\b(?:[A-Z]{2,5}-)?M[0-9]+[a-z]?\b|\b[Mm]ilestones? [A-Z]{2,5}-[0-9]+[a-z]?\b'
)
CLASSES=(repo-name milestones ci-repo spec-file milestone-id)

# scan_class ROOT CLASS -- print every `file:line:text` in ROOT's tracked,
# non-binary files that matches CLASS.  Returns 0 whether or not it matched;
# a `git grep` failure other than "no match" (status 1) aborts the script.
scan_class() {
  local root="$1" class="$2" status=0
  git -C "${root}" grep -n -I -P -e "${PATTERNS[${class}]}" || status=$?
  if [[ ${status} -gt 1 ]]; then
    echo "ERROR: git grep failed (status ${status}) for class ${class}" >&2
    exit 1
  fi
}

# --- Controls ----------------------------------------------------------------
# The planted strings are assembled from pieces for the same reason the
# patterns are: this script must not contain the offences it looks for.
# Each entry is `<class> <text>`; every alternative of every class has one.
control_dir="$(mktemp -d)"
trap 'rm -rf "${control_dir}"' EXIT
git -C "${control_dir}" init -q
PLANTED=(
  "repo-name see codetracer-""specs/some-thing.md"
  "repo-name see codetracer-""pm/spec/some-thing.md"
  "repo-name see metacraft-""specs/policies/rules.md"
  "repo-name see isonim-""pm/issues/x.md"
  "repo-name see metacraft-dev-""guidelines/policies/x.md"
  "milestones see Planned/feature.milestones"".org"
  "ci-repo see [api](../codetracer-""ci/README.md)"
  "ci-repo see codetracer-""ci/rewrite-docs/api.md"
  "ci-repo see codetracer-""ci/docs/api.md"
  "spec-file see Recorder-CLI-""Conventions.md section 4"
  "spec-file see Request-Panel-Live-""Sessions.milestones"".org"
  "milestone-id added in RS-M""6"
  "milestone-id added in M""16a"
  "milestone-id gated by milestone LRC""-4"
)
# Text that must stay clean under every class.
CLEAN=(
  'storage_endpoint_uri: "local://codetracer-ci/storage-service"'
  "see RELEASE-NOTES-2026-05.md, README.md and AGENTS.md"
  "RFC 8259 section 8.1; MiB; a 64-bit MAX"
)
n=0
for entry in "${PLANTED[@]}"; do
  n=$((n + 1))
  printf '%s\n' "${entry#* }" > "${control_dir}/planted-${n}.txt"
done
for line in "${CLEAN[@]}"; do
  printf '%s\n' "${line}" >> "${control_dir}/clean.txt"
done
git -C "${control_dir}" add -A
n=0
for entry in "${PLANTED[@]}"; do
  n=$((n + 1))
  class="${entry%% *}"
  hits="$(scan_class "${control_dir}" "${class}")"
  if ! grep -q "^planted-${n}\.txt:1:" <<<"${hits}"; then
    echo "ERROR: positive control failed: class ${class} did not detect" \
      "'${entry#* }'" >&2
    exit 1
  fi
done
for class in "${CLASSES[@]}"; do
  hits="$(scan_class "${control_dir}" "${class}")"
  if grep -q "^clean\.txt:" <<<"${hits}"; then
    echo "ERROR: negative control failed: class ${class} flagged legitimate" \
      "text:" >&2
    grep "^clean\.txt:" <<<"${hits}" >&2
    exit 1
  fi
done

# --- Real scan ---------------------------------------------------------------
failed=0
for class in "${CLASSES[@]}"; do
  hits="$(scan_class "${ROOT}" "${class}")"
  if [[ -n "${hits}" ]]; then
    failed=1
    echo "private-reference (${class}):" >&2
    sed 's/^/  /' <<<"${hits}" >&2
  fi
done

if [[ ${failed} -ne 0 ]]; then
  echo "FAIL: tracked files reference private planning material; state the" \
    "rule in place instead (see the header of $0)" >&2
  exit 1
fi
echo "OK: no private spec, milestone or policy references in ${ROOT}"
