#!/bin/bash

# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Analyzes git diff changes in a Pull Request against a base reference
# to selectively enable or disable test suites and notebook executions.
# This optimizes CI run times by only triggering relevant test environments
# based on the specific files modified.
#
# Behavior & Logic Flow:
#   0a. Live PR Metadata: On pull requests (when PR_NUMBER and GITHUB_REPOSITORY are set),
#       reads live draft/merged/closed state, title/body `[run-heavy-tests]` tag, and CI labels
#       (`scheduled-only`, `run-tpu7x`, `skip-ci-tests`, `pull ready`) from the GitHub REST API
#       so workflow re-runs see current state. Already-merged/closed Copybara PRs exit early with
#       all test and notebook flags disabled.
#   0. FORCE_ALL_TESTS=true: Bypasses all rules and enables every test suite and
#      notebook (used by the `scheduled-only` PR label).
#   1. Non-PR Events: If not a pull request, enables all test suites and notebooks.
#   2. Changed-file source: Uses the GitHub REST API (paginated `pulls/N/files`) when
#      PR_NUMBER, GITHUB_REPOSITORY and the gh CLI are available; falls back to
#      `git diff origin/<base>...HEAD` if the API is unavailable, fails, returns no
#      files, or hits its 3000-file cap.
#   2a. TPU7X Test Selection: Lists the tpu7x-tests flavors that run a test the PR touched
#      (run_tpu7x_tests, tpu7x_flavors). The `run-tpu7x` label (RUN_TPU7X=true) or a failed
#      detection selects every flavor.
#   3. Empty Diff / Error: If no files are detected or diff fails, runs all core
#      test suites (excluding expensive notebook tests) as a fail-safe.
#   4. Default State: All individual test and notebook flags are initialized to 'false'.
#   5. File Evaluation Loop: Iterates through each changed file:
#      - Evaluates against specific domain rules (notebook workflows, pathways,
#        TPU pre/post-training dependencies, GPU files, inference, etc.) and
#        cumulatively enables corresponding flags.
#      - Tracks any unmatched files.
#   6. Exclusion Filtering: Filters out pre-configured excluded patterns/directories
#      from the unmatched file list.
#   7. Fallback Check: If any truly unmatched files remain, triggers a general fallback
#      enabling all core test suites (excluding notebooks).
#   8. Heavy-Test Gate & Scheduling Flags: Every successful run ends by writing
#      copybara_pr_closed_state, is_scheduled_run, newly_added_only, run_heavy_tests,
#      heavy_tests_gated and heavy_tests_gate_message, which skip the heavy TPU/GPU
#      suites on drafts, while a PR has `skip-ci-tests`, and on Copybara PRs that do
#      not opt in with `[run-heavy-tests]` (see gate_heavy_tests).

set -e

# The latest value of each flag, for the heavy-test gate (GITHUB_OUTPUT keeps the last value written).
declare -A FLAG_VALUES=()

CORE_TEST_FLAGS=(
  run_tests
  run_pretrain_tests
  run_posttrain_tests
  run_pathways_tests
  run_gpu_tests
)
TEST_FLAGS=("${CORE_TEST_FLAGS[@]}" run_notebooks)

# Helper to output a key-value flag to GITHUB_OUTPUT (if set) and stdout
emit_flag() {
  local key="$1"
  local val="$2"
  FLAG_VALUES["$key"]="$val"
  # Only log if value is true
  if [[ "$val" == "true" ]]; then
    echo "$key=$val"
  fi
  # Always write to GITHUB_OUTPUT so GitHub Actions steps have the key
  if [[ -n "$GITHUB_OUTPUT" ]]; then
    echo "$key=$val" >> "$GITHUB_OUTPUT"
  fi
}

# Helper to enable specific test flags and set all others to 'false'
set_test_flags() {
  local enable_tests="$1"
  local enable_notebooks="$2"
  for flag in "${CORE_TEST_FLAGS[@]}"; do
    emit_flag "$flag" "$enable_tests"
  done
  emit_flag "run_notebooks" "$enable_notebooks"
}

# Helper to enable specific flags and set all others to 'false'
enable_flags() {
  local enabled=" $* "
  for flag in "${TEST_FLAGS[@]}"; do
    if [[ "$enabled" == *" $flag "* ]]; then
      emit_flag "$flag" "true"
    fi
  done
}

# Helper to check if a changed file matches a specific domain pattern
matches_pattern() {
  local changed_file="$1"
  local pattern="$2"
  [[ "$changed_file" =~ $pattern ]]
}

# Heavy-test gate (b/571566462, b/586648042): decides whether the heavy TPU/GPU suites (the TPU/GPU
# jobs and the notebooks in ci_pipeline.yml) may run, and writes run_heavy_tests, heavy_tests_gated
# and heavy_tests_gate_message. Non-PR events always run them. For a PR, the first matching rule wins:
#   0. Merged or closed Copybara PRs skip all tests and notebooks (not gated as a failure).
#   1. Drafts never run them. The message says whether marking the PR ready is enough.
#   2. `scheduled-only` (FORCE_ALL_TESTS) runs them: it asks for the full scheduled pipeline.
#   3. `skip-ci-tests` skips them. add_skip_ci_tests_label.yml adds it to new contributor PRs;
#      auto_label_pr.yml removes it when the PR gets the "pull ready" label, and the author can
#      remove it sooner.
#   4. Copybara PRs (`IS_COPYBARA_PR=true`) skip heavy suites by default unless `[run-heavy-tests]`
#      appears in the PR title/body (CL description) or PR commit message.
#   5. A new contributor PR (`opened`) before `skip-ci-tests` has been added and removed skips them:
#      the labeler adds the label in parallel, so the PR may not have it yet. Once `pull ready` is
#      added or `skip-ci-tests` is removed, heavy suites run even on `opened` runs (e.g. first-time
#      fork PRs approved later).
#   6. Otherwise they run.
has_run_heavy_tests_tag() {
  if [[ "${HAS_RUN_HEAVY_TESTS_TAG:-}" == "true" ]]; then
    return 0
  fi
  local commits_text=""
  # On GitHub Actions `pull_request` runs, HEAD is a synthetic merge commit (`HEAD^1`=base, `HEAD^2`=PR head).
  if git rev-parse --verify -q HEAD^2 >/dev/null 2>&1; then
    commits_text=$(git log --format=%B HEAD^1..HEAD^2 2>/dev/null || true)
  elif git rev-parse --verify -q "origin/${BASE_REF}" >/dev/null 2>&1; then
    commits_text=$(git log --format=%B "origin/${BASE_REF}..HEAD" 2>/dev/null || true)
  elif git rev-parse --verify -q "${BASE_REF}" >/dev/null 2>&1; then
    commits_text=$(git log --format=%B "${BASE_REF}..HEAD" 2>/dev/null || true)
  else
    commits_text=$(git log -1 --format=%B HEAD 2>/dev/null || true)
  fi
  grep -Fqi '[run-heavy-tests]' <<< "$commits_text"
}

was_skip_ci_tests_removed() {
  if [[ "${HAS_PULL_READY_LABEL:-}" == "true" ]]; then
    return 0
  fi
  if [[ -z "${PR_NUMBER:-}" || -z "${GITHUB_REPOSITORY:-}" ]]; then
    [[ "${GITHUB_RUN_ATTEMPT:-1}" != "1" ]]
    return
  fi
  local events="" attempt
  for attempt in 1 2 3; do
    if events=$(gh api --paginate "repos/${GITHUB_REPOSITORY}/issues/${PR_NUMBER}/events?per_page=100" \
      --jq '.[] | select(.event == "unlabeled" and .label.name == "skip-ci-tests") | .id'); then
      [[ -n "$events" ]]
      return
    fi
    if (( attempt < 3 )); then
      sleep "${API_RETRY_SLEEP_SECONDS:-5}"
    fi
  done
  echo "::error::Could not read label events for PR #${PR_NUMBER} from GitHub API."
  exit 1
}

gate_heavy_tests() {
  local run_heavy_tests=true heavy_tests_gated=false message="" gets_label_now=false
  local needs_heavy_tests=false flag
  if [[ "$EVENT_NAME" == "pull_request" ]]; then
    if [[ "${EVENT_ACTION:-}" == "opened" && "${IS_COPYBARA_PR:-}" != "true" &&
      "${FORCE_ALL_TESTS:-}" != "true" && "${HAS_SKIP_CI_TESTS_LABEL:-}" != "true" ]] &&
      ! was_skip_ci_tests_removed; then
      gets_label_now=true
    fi
    if [[ -n "$COPYBARA_PR_CLOSED_STATE" ]]; then
      run_heavy_tests=false
    elif [[ "${IS_DRAFT:-}" == "true" ]]; then
      run_heavy_tests=false
      # Once the PR is ready, rule 2 or 6 runs all tests; under rule 3, 4 or 5 it is still gated.
      if [[ "$FORCE_ALL_TESTS" == "true" ]] ||
        [[ "${IS_COPYBARA_PR:-}" != "true" && "${HAS_SKIP_CI_TESTS_LABEL:-}" != "true" && "$gets_label_now" != "true" ]] ||
        { [[ "${IS_COPYBARA_PR:-}" == "true" && "${HAS_SKIP_CI_TESTS_LABEL:-}" != "true" ]] && has_run_heavy_tests_tag; }; then
        message="Heavy tests skipped because this PR is a draft. Mark it 'Ready for review' to run all tests before merging."
      elif [[ "${IS_COPYBARA_PR:-}" == "true" && "${HAS_SKIP_CI_TESTS_LABEL:-}" == "true" ]]; then
        message="Heavy tests skipped because this Copybara PR is a draft with the 'skip-ci-tests' label. Mark it 'Ready for review', remove 'skip-ci-tests', and include '[run-heavy-tests]' in the CL description or commit message to run TPU/GPU suites."
      elif [[ "${IS_COPYBARA_PR:-}" == "true" ]]; then
        message="Heavy tests skipped because this Copybara PR is a draft. Mark it 'Ready for review' and add '[run-heavy-tests]' to the CL description or commit message to run TPU/GPU suites."
      else
        message="Heavy tests skipped because this PR is a draft. Mark it 'Ready for review'; they then run once the PR gets the 'pull ready' label, which a bot adds after 2 approvals (a maintainer adds it to PRs from forks)."
      fi
    elif [[ "$FORCE_ALL_TESTS" == "true" ]]; then
      run_heavy_tests=true
    elif [[ "${HAS_SKIP_CI_TESTS_LABEL:-}" == "true" ]]; then
      run_heavy_tests=false
      if [[ "${IS_COPYBARA_PR:-}" == "true" ]]; then
        message="Heavy tests skipped because this Copybara PR has the 'skip-ci-tests' label. Remove 'skip-ci-tests' and include '[run-heavy-tests]' in the CL description or commit message to run TPU/GPU suites."
      else
        message="Heavy tests skipped because this PR has the 'skip-ci-tests' label. They run once the PR gets the 'pull ready' label, which a bot adds after 2 approvals (a maintainer adds it to PRs from forks). To run them sooner, remove 'skip-ci-tests' or ask a maintainer to."
      fi
    elif [[ "${IS_COPYBARA_PR:-}" == "true" ]] && ! has_run_heavy_tests_tag; then
      run_heavy_tests=false
      message="Heavy tests skipped on this Copybara PR by default. Add '[run-heavy-tests]' to the CL description or commit message to run TPU/GPU suites (or add the 'scheduled-only' label to run the full scheduled pipeline)."
    elif [[ "$gets_label_now" == "true" ]]; then
      run_heavy_tests=false
      message="Heavy tests skipped on the first run of a new PR, which gets the 'skip-ci-tests' label. They run once the PR gets the 'pull ready' label, which a bot adds after 2 approvals (a maintainer adds it to PRs from forks). To run them sooner, remove 'skip-ci-tests' or ask a maintainer to."
    fi
    # Only a change that needs the heavy suites is gated: notebooks run on TPUs, and the test suites that
    # have a TPU/GPU flavor run when run_tests is true (the flags that the heavy jobs check). If you add a
    # heavy job or change the flags a heavy job depends on, update this rule too.
    if [[ "${FLAG_VALUES[run_notebooks]:-}" == "true" ]]; then
      needs_heavy_tests=true
    elif [[ "${FLAG_VALUES[run_tests]:-}" == "true" ]]; then
      for flag in run_pretrain_tests run_posttrain_tests run_pathways_tests run_gpu_tests run_tpu7x_tests; do
        if [[ "${FLAG_VALUES[$flag]:-}" == "true" ]]; then
          needs_heavy_tests=true
        fi
      done
    fi
    if [[ "$run_heavy_tests" == "false" && "$needs_heavy_tests" == "true" ]]; then
      heavy_tests_gated=true
    else
      message=""
    fi
  fi
  # All Required Tests Passed fails on missing or invalid outputs, so always write all three.
  local outputs=(
    "run_heavy_tests=${run_heavy_tests}"
    "heavy_tests_gated=${heavy_tests_gated}"
    "heavy_tests_gate_message=${message}"
  )
  printf '%s\n' "${outputs[@]}"
  if [[ -n "$GITHUB_OUTPUT" ]]; then
    printf '%s\n' "${outputs[@]}" >> "$GITHUB_OUTPUT"
  fi
}

# Every successful run ends here, so the gate outputs come last. If the script fails earlier, they
# stay missing and All Required Tests Passed fails, instead of the heavy suites running ungated.
finish() {
  local is_scheduled_run=false newly_added_only=false
  if [[ "$EVENT_NAME" == "schedule" || "$FORCE_ALL_TESTS" == "true" ]]; then
    is_scheduled_run=true
  fi
  if [[ "$EVENT_NAME" == "pull_request" && "${RUN_TPU7X:-}" != "true" && "$FORCE_ALL_TESTS" != "true" ]]; then
    newly_added_only=true
  fi
  emit_flag "copybara_pr_closed_state" "$COPYBARA_PR_CLOSED_STATE"
  emit_flag "is_scheduled_run" "$is_scheduled_run"
  emit_flag "newly_added_only" "$newly_added_only"
  gate_heavy_tests
  exit 0
}

# Reads the PR's current draft/merged/closed state, `[run-heavy-tests]` opt-in tag (in title/body),
# and CI-controlling labels from the GitHub API so workflow re-runs (`POST /actions/runs/{id}/rerun`),
# which reuse the original webhook payload, see live state.
# When PR_NUMBER and GITHUB_REPOSITORY are set, fails closed if the API or PR schema cannot be read.
fetch_pr_metadata_via_api() {
  if [[ "$EVENT_NAME" != "pull_request" || -z "${PR_NUMBER:-}" || -z "${GITHUB_REPOSITORY:-}" ]]; then
    return 0
  fi
  local pr_meta="" attempt pr_live_state=""
  local meta_re=$'^(true|false)\t(open|closed|merged)\t(true|false)\t(true|false)\t(true|false)\t(true|false)\t(true|false)$'
  for attempt in 1 2 3; do
    if pr_meta=$(gh api "repos/${GITHUB_REPOSITORY}/pulls/${PR_NUMBER}" \
      --jq 'select(type == "object" and (.draft | type == "boolean") and (.labels | type == "array") and (.state == "open" or .state == "closed")) | [.draft, (if .merged == true then "merged" elif .state == "closed" then "closed" else "open" end), any(.labels[]; .name == "scheduled-only"), any(.labels[]; .name == "run-tpu7x"), any(.labels[]; .name == "skip-ci-tests"), any(.labels[]; .name == "pull ready"), (((.title // "") + "\n" + (.body // "")) | ascii_downcase | contains("[run-heavy-tests]"))] | @tsv') &&
      [[ "$pr_meta" =~ $meta_re ]]; then
      IFS=$'\t' read -r IS_DRAFT pr_live_state FORCE_ALL_TESTS RUN_TPU7X HAS_SKIP_CI_TESTS_LABEL HAS_PULL_READY_LABEL HAS_RUN_HEAVY_TESTS_TAG <<< "$pr_meta"
      if [[ "${IS_COPYBARA_PR:-}" == "true" && ("$pr_live_state" == "merged" || "$pr_live_state" == "closed") ]]; then
        COPYBARA_PR_CLOSED_STATE="$pr_live_state"
      else
        COPYBARA_PR_CLOSED_STATE=""
      fi
      echo "Live PR #${PR_NUMBER} state: state=${pr_live_state}, draft=${IS_DRAFT}, scheduled-only=${FORCE_ALL_TESTS}, run-tpu7x=${RUN_TPU7X}, skip-ci-tests=${HAS_SKIP_CI_TESTS_LABEL}, pull-ready=${HAS_PULL_READY_LABEL}, run-heavy-tests-tag=${HAS_RUN_HEAVY_TESTS_TAG}"
      return 0
    fi
    if (( attempt < 3 )); then
      echo "Warning: attempt ${attempt} to read PR #${PR_NUMBER} metadata failed; retrying."
      sleep "${API_RETRY_SLEEP_SECONDS:-5}"
    fi
  done
  echo "::error::Could not read live metadata for PR #${PR_NUMBER} from GitHub API."
  exit 1
}

EVENT_NAME="${EVENT_NAME:-${GITHUB_EVENT_NAME:-pull_request}}"
BASE_REF="${1:-${GITHUB_BASE_REF:-main}}"
# Set to "true" to bypass the per-file rules and run everything, e.g. when a PR
# carries the `scheduled-only` label and should behave like a scheduled run.
# Lowercased so that values such as "True" from manual runs are also honored.
FORCE_ALL_TESTS="${FORCE_ALL_TESTS:-false}"
FORCE_ALL_TESTS="${FORCE_ALL_TESTS,,}"
COPYBARA_PR_CLOSED_STATE=""

fetch_pr_metadata_via_api

if [[ -n "$COPYBARA_PR_CLOSED_STATE" ]]; then
  echo "Copybara PR #${PR_NUMBER:-unknown} is already ${COPYBARA_PR_CLOSED_STATE}; skipping all test and notebook jobs."
  set_test_flags "false" "false"
  emit_flag "run_tpu7x_tests" "false"
  finish
fi

if [[ "$FORCE_ALL_TESTS" == "true" ]]; then
  echo "FORCE_ALL_TESTS is set, running all tests and notebooks"
  set_test_flags "true" "true"
  finish
fi

if [ "$EVENT_NAME" != "pull_request" ]; then
  echo "Not a pull request (event: $EVENT_NAME), running all tests and notebooks"
  set_test_flags "true" "true"
  finish
fi

# GitHub's "List pull requests files" REST endpoint returns at most this many files.
MAX_API_FILES=3000

CHANGED_FILES=""
DIFF_SOURCE=""

# Preferred source: ask GitHub for the PR's changed files. The paginated REST endpoint
# is used on purpose; `gh pr view --json files` silently truncates at 100 files.
# Returns non-zero (and leaves CHANGED_FILES empty) whenever the list cannot be trusted.
list_changed_files_via_api() {
  if [[ -z "${PR_NUMBER:-}" || -z "${GITHUB_REPOSITORY:-}" ]]; then
    return 1
  fi
  if ! command -v gh > /dev/null 2>&1; then
    echo "Note: gh CLI not found; listing changed files with git diff instead."
    return 1
  fi
  local api_files api_count
  # stderr is not captured so it can never be parsed as a filename; it still reaches the log.
  if ! api_files=$(gh api --paginate "repos/${GITHUB_REPOSITORY}/pulls/${PR_NUMBER}/files" --jq '.[].filename'); then
    echo "Warning: GitHub API file listing failed for PR #${PR_NUMBER} (see gh error above); falling back to git diff."
    return 1
  fi
  api_count=$(grep -c . <<< "$api_files" || true)
  if (( api_count == 0 )); then
    echo "Warning: GitHub API returned no files for PR #${PR_NUMBER}; falling back to git diff."
    return 1
  fi
  if (( api_count >= MAX_API_FILES )); then
    echo "Warning: GitHub API returned ${api_count} files, at the endpoint's ${MAX_API_FILES}-file cap, so the list may be truncated; falling back to git diff."
    return 1
  fi
  CHANGED_FILES="$api_files"
  DIFF_SOURCE="GitHub API, PR #${PR_NUMBER}"
}

# Fallback source: diff against the base branch in the local clone.
list_changed_files_via_git() {
  local diff_target="origin/$BASE_REF"
  local fetch_ok="true"
  local fetch_err fetch_errors diff_error
  if ! git rev-parse --verify "$diff_target" > /dev/null 2>&1; then
    fetch_ok="false"
    fetch_errors=""
    # Attempt 1: explicit refspec so the remote-tracking ref is created even on
    # clones whose fetch refspec does not cover the base branch.
    if fetch_err=$(git fetch origin "${BASE_REF}:refs/remotes/origin/${BASE_REF}" 2>&1); then
      fetch_ok="true"
    else
      fetch_errors="refspec fetch: ${fetch_err}"
      # Attempt 2: plain fetch (updates FETCH_HEAD, and on modern git the tracking ref too).
      if fetch_err=$(git fetch origin "$BASE_REF" 2>&1); then
        fetch_ok="true"
      else
        fetch_errors="${fetch_errors}; plain fetch: ${fetch_err}"
        echo "Warning: unable to fetch base ref '${BASE_REF}' from origin: ${fetch_errors}"
      fi
    fi
  fi
  # Only trust FETCH_HEAD if one of OUR fetches succeeded; otherwise it may be a stale
  # ref left by actions/checkout (e.g. the PR merge ref), which would yield a wrong diff.
  if [[ "$fetch_ok" == "true" ]] && ! git rev-parse --verify "$diff_target" > /dev/null 2>&1; then
    if git rev-parse --verify "FETCH_HEAD" > /dev/null 2>&1; then
      echo "Warning: ${diff_target} is not available; falling back to FETCH_HEAD ($(git rev-parse --short FETCH_HEAD))."
      diff_target="FETCH_HEAD"
    fi
  fi

  diff_error=""
  if ! CHANGED_FILES=$(git diff --name-only "${diff_target}...HEAD" 2>/dev/null); then
    diff_error=$(git diff --name-only "${diff_target}...HEAD" 2>&1) || true
    CHANGED_FILES=""
  fi

  if [[ -n "$diff_error" ]]; then
    echo "Warning: git diff encountered an error: $diff_error"
  fi
  DIFF_SOURCE="git diff against ${diff_target}"
}

if ! list_changed_files_via_api; then
  list_changed_files_via_git
fi

echo "Changed files (source: ${DIFF_SOURCE}):"
echo "$CHANGED_FILES"

# TPU7X test selection for tpu7x-tests in ci_pipeline.yml. The detector prints a compact JSON array of the
# flavors that run a test this PR touched, such as ["tpu7x-unit"] or []. It runs as a script because importing
# tests.utils runs tests/utils/__init__.py, whose imports are not installed here. With the run-tpu7x label, or
# if detection fails, tpu7x_flavors stays unset and tpu7x-tests runs every flavor.
TPU7X_FLAVORS_RE='^\[("tpu7x-[a-z0-9-]+"(,"tpu7x-[a-z0-9-]+")*)?\]$'
RUN_TPU7X_TESTS=true
if [[ "${RUN_TPU7X:-}" == "true" ]]; then
  echo "RUN_TPU7X is set, enabling every TPU7X flavor."
elif ! TPU7X_FLAVORS=$(python3 tests/utils/newly_added_detection.py --base "$BASE_REF" --eligible-flavors) ||
  [[ ! "$TPU7X_FLAVORS" =~ $TPU7X_FLAVORS_RE ]]; then
  echo "Warning: TPU7X test detection failed (output: '${TPU7X_FLAVORS:-}'); enabling every TPU7X flavor as a fail-safe."
elif [[ "$TPU7X_FLAVORS" == "[]" ]]; then
  echo "No TPU7X flavor runs a test this PR touched."
  RUN_TPU7X_TESTS=false
else
  echo "TPU7X flavors that run a test this PR touched: ${TPU7X_FLAVORS}"
  emit_flag "tpu7x_flavors" "$TPU7X_FLAVORS"
fi
emit_flag "run_tpu7x_tests" "$RUN_TPU7X_TESTS"

if [ -z "$CHANGED_FILES" ]; then
  echo "No files detected or diff failed. Running core test suites (excluding notebooks) as a fail-safe."
  set_test_flags "true" "false"
  finish
fi

# Disable all tests by default
set_test_flags "false" "false"

# Array to track files that didn't match any known pattern
UNMATCHED_FILES=()

# Pre-populated list of excluded patterns/files that shouldn't trigger tests
EXCLUDED_FILES=(
  '^\.agents/'
  '^\.gemini/'
  '\.github/workflows/update_changelog.yml$'
  '^\.github/workflows/ci_pulse_publish\.yml$'
  '^\.github/scripts/'
  '^tools/'
  '^tests/dev/'
  '\.md$'
  'src/maxtext/version.py$'
)

# Loop through every changed file
while IFS= read -r file; do
  [[ -z "$file" ]] && continue

  matched=false

  # Notebook workflows changes
  if matches_pattern "$file" "\.github/workflows/run_jupyter_notebooks.yml$"; then
    echo "Notebook workflow changed, enabling notebook tests."
    enable_flags run_notebooks
    matched=true
  fi

  # Pathways workflow changes
  if matches_pattern "$file" "\.github/workflows/run_pathways_tests.yml$"; then
    echo "Pathways workflow changed, enabling all pathways tests."
    enable_flags run_tests run_pathways_tests
    matched=true
  fi

  # TPU pre-training dependencies changes
  if matches_pattern "$file" "src/dependencies/requirements/generated_requirements/tpu-requirements.txt$|src/dependencies/extra_deps/pre_train_github_deps\.txt$|src/dependencies/scripts/install_pre_train_extra_deps\.py$"; then
    echo "TPU pre-training dependencies changed, enabling TPU pre-training tests."
    enable_flags run_tests run_pretrain_tests run_pathways_tests
    matched=true
  fi

  # TPU post-training dependencies changes
  if matches_pattern "$file" "src/dependencies/requirements/generated_requirements/tpu-post-train-requirements.txt$|src/dependencies/extra_deps/post_train_github_deps\.txt$|src/dependencies/scripts/install_post_train_extra_deps\.py$"; then
    echo "TPU post-training dependencies changed, enabling TPU post-training tests."
    enable_flags run_tests run_posttrain_tests run_pathways_tests
    matched=true
  fi

  # GPU dependencies changes
  if matches_pattern "$file" "src/dependencies/requirements/generated_requirements/cuda12-requirements.txt$|src/dependencies/extra_deps/pre_train_github_deps\.txt$|src/dependencies/scripts/install_pre_train_extra_deps\.py$"; then
    echo "GPU dependencies changed, enabling GPU tests."
    enable_flags run_tests run_gpu_tests
    matched=true
  fi

  # GPU configs/source/test changes
  if matches_pattern "$file" "src/maxtext/configs/gpu/|src/maxtext/inference/gpu/|tests/end_to_end/gpu/"; then
    echo "GPU files changed, enabling GPU tests."
    enable_flags run_tests run_gpu_tests
    matched=true
  fi

  # Post-training source/test changes
  if matches_pattern "$file" "src/maxtext/trainers/post_train/|src/maxtext/training_engine/|src/maxtext/experimental/maxtext_engine/|tests/post_training/"; then
    echo "Post-training files changed, enabling TPU post-training tests."
    enable_flags run_tests run_posttrain_tests
    matched=true
  fi

  # General inference only changes
  if matches_pattern "$file" "src/maxtext/inference/|tests/inference/"; then
    echo "Inference files changed, enabling TPU pre-training tests."
    enable_flags run_tests run_pretrain_tests
    matched=true
  fi

  # Notebook files changed
  if matches_pattern "$file" "\.ipynb$"; then
    echo "Notebook files changed, enabling notebook tests."
    enable_flags run_notebooks
    matched=true
  fi

  # If no rule matched this file, track it as unmatched
  if [[ "$matched" == "false" ]]; then
    UNMATCHED_FILES+=("$file")
  fi

done <<< "$CHANGED_FILES"

# Filter out pre-populated EXCLUDED_FILES from UNMATCHED_FILES
FINAL_UNMATCHED_FILES=()
for file in "${UNMATCHED_FILES[@]}"; do
  is_excluded="false"
  for excluded in "${EXCLUDED_FILES[@]}"; do
    if matches_pattern "$file" "$excluded"; then
      is_excluded="true"
      break
    fi
  done
  if [[ "$is_excluded" == "false" ]]; then
    FINAL_UNMATCHED_FILES+=("$file")
  fi
done

# If there are any unmatched files, trigger general fallback
if [ ${#FINAL_UNMATCHED_FILES[@]} -gt 0 ]; then
  echo "The following changed files did not match any specific domain rules:"
  printf '  - %s\n' "${FINAL_UNMATCHED_FILES[@]}"
  echo "Enabling all test suites except notebook tests as a fallback."
  enable_flags "${CORE_TEST_FLAGS[@]}"
fi

if [[ "${RUN_TPU7X:-}" == "true" ]]; then
  echo "RUN_TPU7X is set, enabling run_tests so that tpu7x-tests can run."
  enable_flags run_tests
fi

finish
