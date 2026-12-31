#!/bin/sh
# Decide whether a push to a pull request needs the macOS jobs of ci.yml.
#
#   ./scripts/ci-scope.sh BEFORE_SHA HEAD_SHA BASE_REF
#   ./scripts/ci-scope.sh --linux-tests
#
# Inputs
#   BEFORE_SHA  the head of the pull request before the push
#               (`github.event.before`).
#   HEAD_SHA    the head of the pull request after the push.
#   BASE_REF    the tip of the base branch, for example origin/main.
#   TEST_RESULT, RELEASE_BUILD_RESULT
#               the conclusions of the jobs `test` and `release-build` on
#               BEFORE_SHA. Only the exact word `success` is green.
#
# Output
#   One word on stdout: `docs` or `full`. The reason goes to stderr.
#   `docs`: the macOS jobs can be skipped. `full`: every job runs.
#   With --linux-tests: the `swift test` arguments that select the test
#   classes of LINUX_TESTS, on one line.
#
# `docs` needs all of these. Anything else, and any error, gives `full`.
#   - BEFORE_SHA, HEAD_SHA and BASE_REF resolve to commits.
#   - TEST_RESULT and RELEASE_BUILD_RESULT are both `success`. A skipped
#     job is not green, so the push after a `docs` push runs every job.
#   - BASE_REF is an ancestor of BEFORE_SHA. A pull request job tests the
#     merge of the head into the base. With the base inside BEFORE_SHA, the
#     two tested trees are the trees of BEFORE_SHA and HEAD_SHA.
#   - The diff of the two trees is not empty, and every changed path is
#     under docs/goals/. Renames are off, so a file that moves in from
#     outside shows its old path too. A path that git prints in quotes (a
#     non-ASCII name) does not count as under docs/goals/.
#
# Exit status
#   0 always. A caller that cannot run the script uses `full`.
set -u

# The test classes that read this repository's own docs/goals/, as
# `<target>.<class>`. All of them run on Linux, so the `linux-build` job of
# ci.yml runs them on every run, and a `docs` push is still proven there.
# How the list was made (2026-12-31): each test class ran alone on macOS
# after a reset of every access time under docs/goals/; these classes read
# a file there. CIScopeTests fails when a test file that looks up the
# repository and names docs/goals/ is not here. A new reader that cannot
# run on Linux needs a rule here that sends the paths it reads to `full`.
LINUX_TESTS="
KittermCLITests.CIScopeTests
KittermCLITests.ChoreFilesMergeTests
KittermCLITests.ForemanProtocolRulesTests
KittermCLITests.GoalCommandTests
KittermCLITests.GoalCostTests
KittermCLITests.GoalsLayoutDocsTests
KittermCLITests.LoopBaseBranchRulesTests
KittermCLITests.LoopBranchNameRulesTests
KittermCLITests.LoopFloorRulesTests
KittermCLITests.LoopPullRequestRulesTests
KittermCLITests.LoopScopeRulesTests
KittermCLITests.LoopWordCeilingTests
KittermCLITests.RecordParsersAgreeTests
KittermCLITests.StaleLoopPhrasesTests
KittermDaemonTests.KnowledgeCostTests
KittermDaemonTests.KnowledgeRoundTests
KittermDaemonTests.KnowledgeRouteTests
KittermDaemonTests.KnowledgeSummaryTests
KittermDaemonTests.KnowledgeTaskTests
"

# One test of a listed class fails on Linux: a Double differs in its last
# digit. It builds its fixture in a temporary folder and reads no file under
# docs/goals/, so the Linux step loses no proof of a document without it.
LINUX_SKIP="GoalCostTests/testTheJSONOfTheCorpusFixture"

if [ "${1:-}" = "--linux-tests" ]; then
    ARGS=""
    for CLASS in $LINUX_TESTS; do
        ARGS="$ARGS --filter $CLASS/"
    done
    echo "${ARGS# } --skip $LINUX_SKIP"
    exit 0
fi

full() {
    echo "ci-scope: full: $1" >&2
    echo full
    exit 0
}

[ "$#" -eq 3 ] || full "usage: ci-scope.sh BEFORE_SHA HEAD_SHA BASE_REF"
BEFORE="$1"
HEAD_SHA="$2"
BASE="$3"

for REF in "$BEFORE" "$HEAD_SHA" "$BASE"; do
    [ -n "$REF" ] || full "an empty ref"
    git rev-parse --verify --quiet "$REF^{commit}" >/dev/null 2>&1 ||
        full "cannot resolve '$REF'"
done

[ "${TEST_RESULT:-}" = success ] ||
    full "the job test on $BEFORE is '${TEST_RESULT:-}', not success"
[ "${RELEASE_BUILD_RESULT:-}" = success ] ||
    full "the job release-build on $BEFORE is '${RELEASE_BUILD_RESULT:-}', not success"

git merge-base --is-ancestor "$BASE" "$BEFORE" 2>/dev/null ||
    full "$BASE is not an ancestor of $BEFORE, so the base moved after the green run"

PATHS="$(git -c core.quotepath=true diff --name-only --no-renames "$BEFORE" "$HEAD_SHA" --)" ||
    full "git diff failed"
[ -n "$PATHS" ] || full "the diff is empty"

OUTSIDE="$(printf '%s\n' "$PATHS" | grep -v '^docs/goals/' | head -n 1)"
[ -z "$OUTSIDE" ] || full "a changed path is not under docs/goals/: $OUTSIDE"

echo "ci-scope: docs: every changed path is under docs/goals/ and $BEFORE was green" >&2
echo docs
