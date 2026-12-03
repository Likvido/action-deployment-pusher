#!/usr/bin/env bash
# Tests for scripts/lib.sh and scripts/push-deployment.sh against a stubbed curl. Needs bash, jq, yq and openssl.
set -u

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS_DIR="$TESTS_DIR/../scripts"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

TOKEN="ghs_test_token_must_not_be_logged"
PASSED=0
FAILED=0
FAILED_NAMES=""

# --- Helpers ---------------------------------------------------------------------------------------------------

new_stub() {
    STUB_DIR="$WORK_DIR/$1"
    mkdir -p "$STUB_DIR/responses"
    export STUB_DIR
    QUEUED=0
}

# queue STATUS BODY [HEADER_LINES]
queue() {
    QUEUED=$((QUEUED + 1))
    local r="$STUB_DIR/responses/$QUEUED"
    echo "$1" > "$r.status"
    printf '%s' "$2" > "$r.body"
    printf '%s' "${3-}" > "$r.headers"
}

# slow SECONDS: the last queued response takes SECONDS on the fake clock.
slow() {
    echo "$1" > "$STUB_DIR/responses/$QUEUED.seconds"
}

# queue_conflicts N: N attempts that each read the file and get a 409 on the push.
queue_conflicts() {
    local i
    for ((i = 0; i < $1; i++)); do
        queue 200 "$(file_body abc old)"
        queue 409 "$(error_body "$PATH_A is at def but expected abc")"
    done
}

# queue_curl_error EXIT_CODE: no HTTP response, as when the connection fails.
queue_curl_error() {
    QUEUED=$((QUEUED + 1))
    echo "000" > "$STUB_DIR/responses/$QUEUED.status"
    echo "$1" > "$STUB_DIR/responses/$QUEUED.rc"
}

# queue_cut_off STATUS EXIT_CODE: GitHub sent a status line, then the transfer broke off.
queue_cut_off() {
    QUEUED=$((QUEUED + 1))
    echo "$1" > "$STUB_DIR/responses/$QUEUED.status"
    printf '{"sha":"ab' > "$STUB_DIR/responses/$QUEUED.body"
    echo "$2" > "$STUB_DIR/responses/$QUEUED.rc"
}

file_body() {
    jq -n --arg sha "$1" --arg content "$(printf '%s' "$2" | base64 | tr -d '\n')" '{sha: $sha, content: $content}'
}

error_body() {
    jq -n --arg message "$1" '{message: $message, documentation_url: "https://docs.github.com"}'
}

PUT_OK='{"commit":{"sha":"c1"}}'

# run_lib COMMAND...: runs a lib.sh function in a subshell with the stub curl, sleep and date (a fake clock that
# only sleep and slow responses move). Set TEST_RANDOM_SEED to make the backoff's random waits repeatable.
run_lib() {
    OUTPUT=$(
        exec 2>&1
        export PATH="$TESTS_DIR/stubs:$PATH"
        export PUSHER_APP_NAME=app PUSHER_ENVIRONMENT=staging PUSHER_NEW_IMAGE_NAME=registry/app:2
        # shellcheck source=../scripts/lib.sh
        source "$SCRIPTS_DIR/lib.sh"
        REPO_OWNER=Likvido
        REPO_NAME=Likvido.Kubernetes
        if [[ -n "${TEST_RANDOM_SEED-}" ]]; then
            RANDOM=$TEST_RANDOM_SEED
        fi
        "$@"
        rc=$?
        cleanup_response_files
        exit $rc
    )
    RC=$?
}

calls() {
    if [[ -f "$STUB_DIR/calls.log" ]]; then wc -l < "$STUB_DIR/calls.log" | tr -d ' '; else echo 0; fi
}

sleeps() {
    if [[ -f "$STUB_DIR/sleeps" ]]; then wc -l < "$STUB_DIR/sleeps" | tr -d ' '; else echo 0; fi
}

# sleep_n N: the Nth wait.
sleep_n() {
    sed -n "${1}p" "$STUB_DIR/sleeps" 2>/dev/null
}

total_sleep() {
    if [[ -f "$STUB_DIR/sleeps" ]]; then awk '{ s += $1 } END { print s + 0 }' "$STUB_DIR/sleeps"; else echo 0; fi
}

# --- Assertions ------------------------------------------------------------------------------------------------

CURRENT_FAILURES=""

fail() {
    CURRENT_FAILURES="${CURRENT_FAILURES}    $1"$'\n'
}

assert_eq() {
    [[ "$2" == "$3" ]] || fail "$1: expected '$3', got '$2'"
}

assert_output_contains() {
    [[ "$OUTPUT" == *"$1"* ]] || fail "output does not contain '$1'"
}

assert_output_lacks() {
    [[ "$OUTPUT" != *"$1"* ]] || fail "output contains '$1'"
}

assert_call() {
    local line
    line=$(sed -n "${1}p" "$STUB_DIR/calls.log" 2>/dev/null)
    [[ "$line" == "$2" ]] || fail "call $1: expected '$2', got '$line'"
}

finish_test() {
    # The ::add-mask:: line is the one place the token may appear; the runner hides it.
    [[ "$(grep -v '^::add-mask::' <<< "$OUTPUT")" != *"$TOKEN"* ]] || fail "output contains the token"
    [[ ! -f "$STUB_DIR/unexpected" ]] || fail "curl was called more often than responses were queued"
    if [[ -z "$CURRENT_FAILURES" ]]; then
        PASSED=$((PASSED + 1))
        echo "ok   $1"
    else
        FAILED=$((FAILED + 1))
        FAILED_NAMES="$FAILED_NAMES $1"
        echo "FAIL $1"
        printf '%s' "$CURRENT_FAILURES"
        echo "    output:"
        echo "$OUTPUT" | sed 's/^/      /'
    fi
    CURRENT_FAILURES=""
}

PATH_A="production/apps/ns/app/deployment.yaml"
CONTENTS_URL="https://api.github.com/repos/Likvido/Likvido.Kubernetes/contents/$PATH_A"

push() {
    run_lib update_or_create_file_via_api "$PATH_A" "new content" "$TOKEN"
}

# --- update_or_create_file_via_api ------------------------------------------------------------------------------

new_stub update-200
queue 200 "$(file_body abc old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 2
assert_call 1 "GET $CONTENTS_URL?ref=main"
assert_call 2 "PUT $CONTENTS_URL sha=abc"
assert_eq content "$(jq -r .content "$STUB_DIR/request-2.json" | base64 -d)" "new content"
assert_eq message "$(jq -r .message "$STUB_DIR/request-2.json")" "Update app in the staging environment to registry/app:2"
assert_eq sleeps "$(sleeps)" 0
assert_output_contains "Attempt 1 (0 of 600 seconds used)"
assert_output_contains "Push successful on attempt 1, after waiting 0 seconds in total (0 seconds since the first attempt)."
finish_test "update of an existing file (200)"

new_stub create-201
queue 404 "$(error_body 'Not Found')"
queue 201 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_call 2 "PUT $CONTENTS_URL sha=none"
finish_test "create of a new file (404 then 201)"

new_stub put-403
queue 200 "$(file_body abc old)"
queue 403 "$(error_body 'You have exceeded a secondary rate limit.')" $'retry-after: 60\nx-ratelimit-remaining: 4000\nx-ratelimit-reset: 1764755000\nx-github-request-id: AB12:3456\ncontent-type: application/json'
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_eq sleeps "$(sleeps)" 0
assert_output_contains "GitHub answered HTTP 403: You have exceeded a secondary rate limit."
assert_output_contains "retry-after: 60"
assert_output_contains "x-ratelimit-remaining: 4000"
assert_output_contains "x-github-request-id: AB12:3456"
assert_output_contains "documentation_url"
assert_output_lacks "content-type"
assert_output_contains "::error::Push of $PATH_A stopped: GitHub refused the request with HTTP 403"
finish_test "403 on the push stops at once"

new_stub put-429
queue 200 "$(file_body abc old)"
queue 429 "$(error_body 'API rate limit exceeded')" $'retry-after: 30'
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_eq sleeps "$(sleeps)" 0
assert_output_contains "GitHub answered HTTP 429: API rate limit exceeded"
assert_output_contains "retry-after: 30"
finish_test "429 on the push stops at once"

new_stub put-409
queue 200 "$(file_body abc old)"
queue 409 "$(error_body "$PATH_A does not match abc")"
queue 200 "$(file_body def old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 4
assert_eq sleeps "$(sleeps)" 1
assert_call 4 "PUT $CONTENTS_URL sha=def"
assert_output_contains "GitHub answered HTTP 409"
finish_test "409 is retried with the new SHA"

new_stub put-422-sha
queue 404 "$(error_body 'Not Found')"
queue 422 "$(error_body 'Invalid request. "sha" wasn'"'"'t supplied.')"
queue 200 "$(file_body def old)"
queue 201 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 4
assert_call 4 "PUT $CONTENTS_URL sha=def"
finish_test "422 about the SHA is retried"

new_stub put-422-other
queue 200 "$(file_body abc old)"
queue 422 "$(error_body 'Invalid request. content is not valid Base64.')"
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_eq sleeps "$(sleeps)" 0
finish_test "422 for another reason is not retried"

new_stub put-5xx
queue 200 "$(file_body abc old)"
queue 502 "Bad gateway"
queue 200 "$(file_body abc old)"
queue 503 "$(error_body 'Service unavailable')"
queue 200 "$(file_body abc old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 6
assert_eq sleeps "$(sleeps)" 2
assert_output_contains "GitHub answered HTTP 502"
assert_output_contains "Response body: Bad gateway"
finish_test "5xx is retried"

new_stub put-curl-error
queue 200 "$(file_body abc old)"
queue_curl_error 28
queue 200 "$(file_body abc old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_output_contains "no HTTP response from GitHub (curl exit code 28)"
finish_test "a network error is retried"

new_stub get-cut-off
queue_cut_off 200 18
queue 200 "$(file_body abc old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 3
assert_call 3 "PUT $CONTENTS_URL sha=abc"
assert_output_contains "no HTTP response from GitHub (curl exit code 18)"
finish_test "a read cut off after the status line is retried"

new_stub put-other-4xx
queue 200 "$(file_body abc old)"
queue 404 "$(error_body 'Not Found')"
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
finish_test "another 4xx on the push is not retried"

new_stub get-403
queue 403 "$(error_body 'You have exceeded a secondary rate limit.')" $'retry-after: 60'
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 1
assert_output_contains "Reading $PATH_A: GitHub answered HTTP 403"
assert_output_contains "retry-after: 60"
assert_output_contains "stopped while reading the current file"
finish_test "a 403 on the read stops at once, without a create"

new_stub get-401
queue 401 "$(error_body 'Bad credentials')"
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 1
finish_test "a 401 on the read stops at once, without a create"

new_stub get-500
queue 500 "$(error_body 'Server Error')"
queue 200 "$(file_body abc old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 3
assert_call 3 "PUT $CONTENTS_URL sha=abc"
finish_test "a 5xx on the read is retried, never turned into a create"

new_stub get-200-no-sha
queue 200 '[{"name":"deployment.yaml"}]'
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 1
finish_test "a 200 read without a SHA stops"

new_stub time-limit
queue_conflicts 60
PUSH_TIME_LIMIT_SECONDS=30 TEST_RANDOM_SEED=7 push
assert_eq rc "$RC" 1
assert_eq "total wait" "$(total_sleep)" 30
attempts=$(grep -c '^Attempt ' <<< "$OUTPUT")
assert_eq "attempts after the last wait" "$attempts" $(($(sleeps) + 1))
assert_output_contains "failed after $attempts attempts in 30 seconds, giving up: no time left for another attempt within the time limit of 30 seconds. Last answer: HTTP 409."
finish_test "retries stop at the time limit, not after a number of attempts"

new_stub time-limit-slow-requests
queue 200 "$(file_body abc old)"
queue 409 "$(error_body 'is at def but expected abc')"
slow 31
PUSH_TIME_LIMIT_SECONDS=30 push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_eq sleeps "$(sleeps)" 0
assert_output_contains "failed after 1 attempts in 31 seconds, giving up: no time left for another attempt within the time limit of 30 seconds"
finish_test "the time limit counts from the first attempt, requests included"

new_stub backoff-grows
queue_conflicts 39
queue 200 "$(file_body abc old)"
queue 200 "$PUT_OK"
PUSH_TIME_LIMIT_SECONDS=100000 TEST_RANDOM_SEED=11 push
assert_eq rc "$RC" 0
assert_eq sleeps "$(sleeps)" 39
for n in 1 2 3 4 5 6 7 20 39; do
    ceiling=$(( n >= 6 ? 60 : 2 << (n - 1) ))
    (( $(sleep_n "$n") <= ceiling )) || fail "wait $n: $(sleep_n "$n") is above $ceiling"
done
late_max=$(sed -n '6,39p' "$STUB_DIR/sleeps" | sort -n | tail -n 1)
(( late_max > 32 )) || fail "waits after attempt 6 never went above 32 seconds (max $late_max)"
finish_test "the wait grows with each attempt and stays under the cap"

new_stub retry-after
queue 200 "$(file_body abc old)"
queue 409 "$(error_body 'is at def but expected abc')" $'retry-after: 5'
queue 200 "$(file_body def old)"
queue 409 "$(error_body 'is at ghi but expected def')" $'Retry-After: 7'
queue 200 "$(file_body ghi old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
assert_eq "wait 1" "$(sleep_n 1)" 5
assert_eq "wait 2" "$(sleep_n 2)" 7
assert_output_contains "Push failed, retrying in 5 seconds (retry-after: 5)..."
assert_output_contains "Attempt 3 (12 of 600 seconds used)"
assert_output_contains "Push successful on attempt 3, after waiting 12 seconds in total (12 seconds since the first attempt)."
finish_test "retry-after is honoured and the success line reports attempts and total wait"

new_stub retry-after-past-limit
queue 200 "$(file_body abc old)"
queue 503 "$(error_body 'Service unavailable')" $'retry-after: 120'
PUSH_TIME_LIMIT_SECONDS=60 push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_eq sleeps "$(sleeps)" 0
assert_output_contains "GitHub asked to wait 120 seconds (retry-after), longer than the 60 seconds left."
assert_output_contains "giving up: no time left for another attempt within the time limit of 60 seconds. Last answer: HTTP 503."
finish_test "a retry-after past the time limit stops without waiting"

new_stub retry-after-date
queue 200 "$(file_body abc old)"
queue 503 "$(error_body 'Service unavailable')" $'retry-after: Wed, 21 Oct 2026 07:28:00 GMT'
queue 200 "$(file_body abc old)"
queue 200 "$PUT_OK"
push
assert_eq rc "$RC" 0
(( $(sleep_n 1) <= 2 )) || fail "wait 1: $(sleep_n 1) is above the first backoff ceiling of 2"
assert_output_lacks "(retry-after:"
finish_test "a retry-after that is not a number of seconds is ignored"

new_stub put-429-retry-after
queue 200 "$(file_body abc old)"
queue 429 "$(error_body 'API rate limit exceeded')" $'retry-after: 1'
push
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_eq sleeps "$(sleeps)" 0
finish_test "429 stops at once even with a short retry-after"

# --- backoff ----------------------------------------------------------------------------------------------------

ceilings() {
    local n
    for n in 1 2 3 4 5 6 7 30; do backoff_ceiling "$n"; done | tr '\n' ' '
}

# distinct_delays ATTEMPT: every value 500 draws of backoff_delay produced.
distinct_delays() {
    local i
    for ((i = 0; i < 500; i++)); do
        backoff_delay "$1"
        echo "$BACKOFF_DELAY"
    done | sort -n | uniq | tr '\n' ' '
}

new_stub backoff-ceiling
run_lib ceilings
assert_eq ceilings "$OUTPUT" "2 4 8 16 32 60 60 60 "
finish_test "backoff_ceiling doubles from 2 seconds up to the 60 second cap"

new_stub backoff-delay
run_lib distinct_delays 3
assert_eq "delays for attempt 3" "$OUTPUT" "0 1 2 3 4 5 6 7 8 "
finish_test "backoff_delay draws from 0 to the ceiling (full jitter)"

# --- file_exists_via_api ----------------------------------------------------------------------------------------

new_stub exists-200
queue 200 "$(file_body abc 'kind: Deployment')"
run_lib file_exists_via_api "$PATH_A" "$TOKEN"
assert_eq rc "$RC" 0
finish_test "file_exists_via_api: 200 means it exists"

new_stub exists-404
queue 404 "$(error_body 'Not Found')"
run_lib file_exists_via_api "$PATH_A" "$TOKEN"
assert_eq rc "$RC" 1
finish_test "file_exists_via_api: 404 means it does not exist"

new_stub exists-403
queue 403 "$(error_body 'Resource not accessible by integration')"
run_lib file_exists_via_api "$PATH_A" "$TOKEN"
assert_eq rc "$RC" 2
assert_eq calls "$(calls)" 1
assert_output_contains "GitHub answered HTTP 403: Resource not accessible by integration"
finish_test "file_exists_via_api: 403 is an error, not a missing file"

new_stub exists-5xx
queue 503 "$(error_body 'Service unavailable')"
queue 200 "$(file_body abc 'kind: Deployment')"
run_lib file_exists_via_api "$PATH_A" "$TOKEN"
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 2
finish_test "file_exists_via_api: 5xx is retried"

new_stub exists-exhausted
queue 503 "x"
queue 503 "x"
READ_MAX_ATTEMPTS=2 run_lib file_exists_via_api "$PATH_A" "$TOKEN"
assert_eq rc "$RC" 2
assert_eq calls "$(calls)" 2
assert_eq sleeps "$(sleeps)" 1
finish_test "file_exists_via_api: gives up after the last attempt"

new_stub exists-retry-after
queue 503 "$(error_body 'Service unavailable')" $'retry-after: 20'
queue 200 "$(file_body abc 'kind: Deployment')"
run_lib file_exists_via_api "$PATH_A" "$TOKEN"
assert_eq rc "$RC" 0
assert_eq "wait 1" "$(sleep_n 1)" 20
assert_output_contains "Reading $PATH_A failed, retrying in 20 seconds (retry-after: 20)..."
finish_test "file_exists_via_api: honours retry-after"

new_stub exists-time-limit
queue 503 "$(error_body 'Service unavailable')"
slow 40
PUSH_TIME_LIMIT_SECONDS=30 run_lib file_exists_via_api "$PATH_A" "$TOKEN"
assert_eq rc "$RC" 2
assert_eq calls "$(calls)" 1
assert_eq sleeps "$(sleeps)" 0
finish_test "file_exists_via_api: stops at the time limit"

# --- fetch_installation_token -----------------------------------------------------------------------------------

new_stub token-201
queue 201 "{\"token\":\"$TOKEN\"}"
run_lib fetch_installation_token jwt 123
assert_eq rc "$RC" 0
assert_eq token "$OUTPUT" "$TOKEN"
assert_call 1 "POST https://api.github.com/app/installations/123/access_tokens"
OUTPUT=""
finish_test "fetch_installation_token prints the token"

new_stub token-403
queue 403 "$(error_body 'Bad credentials')"
run_lib fetch_installation_token jwt 123
assert_eq rc "$RC" 1
assert_output_contains "Fetching the installation token: GitHub answered HTTP 403: Bad credentials"
finish_test "fetch_installation_token logs the status on failure"

# --- push-deployment.sh end to end -------------------------------------------------------------------------------

PRIVATE_KEY_B64=$(openssl genrsa 2048 2>/dev/null | base64 | tr -d '\n')
DIR="staging/apps/ns/app"
BASE_URL="https://api.github.com/repos/Likvido/Likvido.Kubernetes/contents/$DIR"
DEPLOYMENT_YAML='apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
spec:
  template:
    spec:
      containers:
        - name: app
          image: registry/app:1'

run_main() {
    OUTPUT=$(
        exec 2>&1
        export PATH="$TESTS_DIR/stubs:$PATH"
        export PUSHER_REPO_URL=https://github.com/Likvido/Likvido.Kubernetes
        export PUSHER_ENVIRONMENT=staging PUSHER_NAMESPACE=ns PUSHER_APP_NAME=app
        export PUSHER_NEW_IMAGE_NAME=registry/app:2
        export PUSHER_GITHUB_APP_ID=1 PUSHER_INSTALLATION_ID=123
        export PUSHER_GITHUB_APP_PRIVATE_KEY="$PRIVATE_KEY_B64"
        export PUSHER_DEPLOYMENT_FILE="${1-}"
        bash "$SCRIPTS_DIR/push-deployment.sh"
    )
    RC=$?
}

new_stub main-placeholder
queue 201 "{\"token\":\"$TOKEN\"}"
queue 404 "$(error_body 'Not Found')"
queue 404 "$(error_body 'Not Found')"
queue 201 "$PUT_OK"
queue 404 "$(error_body 'Not Found')"
run_main
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 5
assert_call 4 "PUT $BASE_URL/add-deployment-here.txt sha=none"
assert_call 5 "GET $BASE_URL/fake-cronjob.yaml?ref=main"
assert_eq content "$(jq -r .content "$STUB_DIR/request-4.json" | base64 -d)" "registry/app:2"
assert_output_contains "Deployment file updated successfully"
assert_output_contains "::add-mask::"
finish_test "main: no deployment.yaml writes the placeholder"

new_stub main-update
queue 201 "{\"token\":\"$TOKEN\"}"
queue 200 "$(file_body abc "$DEPLOYMENT_YAML")"
queue 200 "$(file_body abc "$DEPLOYMENT_YAML")"
queue 200 "$PUT_OK"
queue 404 "$(error_body 'Not Found')"
run_main
assert_eq rc "$RC" 0
assert_call 4 "PUT $BASE_URL/deployment.yaml sha=abc"
assert_eq image "$(jq -r .content "$STUB_DIR/request-4.json" | base64 -d | yq '.spec.template.spec.containers[0].image')" "registry/app:2"
finish_test "main: an existing deployment.yaml gets the new image"

new_stub main-read-403
queue 201 "{\"token\":\"$TOKEN\"}"
queue 403 "$(error_body 'You have exceeded a secondary rate limit.')" $'retry-after: 60'
run_main
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_output_contains "::error::Could not read $DIR/deployment.yaml"
assert_output_lacks "add-deployment-here"
finish_test "main: a refused read fails the step and writes no placeholder"

new_stub main-put-429
queue 201 "{\"token\":\"$TOKEN\"}"
queue 200 "$(file_body abc "$DEPLOYMENT_YAML")"
queue 200 "$(file_body abc "$DEPLOYMENT_YAML")"
queue 429 "$(error_body 'API rate limit exceeded')" $'retry-after: 30'
run_main
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 4
assert_output_contains "Error: Failed to update deployment file"
finish_test "main: a 429 on the push fails the step"

new_stub main-read-exhausted
queue 201 "{\"token\":\"$TOKEN\"}"
queue 503 "x"
queue 503 "x"
queue 503 "x"
queue 503 "x"
queue 503 "x"
run_main
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 6
assert_output_contains "::error::Could not read $DIR/deployment.yaml: the last attempt failed too"
assert_output_lacks "add-deployment-here"
finish_test "main: a read that keeps failing fails the step and writes no placeholder"

new_stub main-given-file-missing
queue 201 "{\"token\":\"$TOKEN\"}"
queue 404 "$(error_body 'Not Found')"
run_main "custom/deployment.yaml"
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 2
assert_output_contains "The specified deployment file does not exist"
finish_test "main: a given deployment file that does not exist fails the step"

new_stub main-token-403
queue 403 "$(error_body 'A JSON web token could not be decoded')"
run_main
assert_eq rc "$RC" 1
assert_eq calls "$(calls)" 1
assert_output_contains "Fetching the installation token: GitHub answered HTTP 403"
assert_output_contains "Failed to obtain a valid installation token."
finish_test "main: a failed token request fails the step"

new_stub main-cronjob
CRONJOB_YAML='apiVersion: batch/v1
kind: CronJob
metadata:
  name: app-fake
  annotations: {}'
queue 201 "{\"token\":\"$TOKEN\"}"
queue 200 "$(file_body abc "$DEPLOYMENT_YAML")"
queue 200 "$(file_body abc "$DEPLOYMENT_YAML")"
queue 200 "$PUT_OK"
queue 200 "$(file_body cj1 "$CRONJOB_YAML")"
queue 200 "$(file_body cj1 "$CRONJOB_YAML")"
queue 403 "$(error_body 'You have exceeded a secondary rate limit.')"
run_main
assert_eq rc "$RC" 0
assert_eq calls "$(calls)" 7
assert_call 7 "PUT $BASE_URL/fake-cronjob.yaml sha=cj1"
assert_eq annotation "$(jq -r .content "$STUB_DIR/request-7.json" | base64 -d | yq '.metadata.annotations."app.likvido.com/last-updated-image"')" "registry/app:2"
finish_test "main: the fake cron job update stays best effort"

echo
echo "$PASSED passed, $FAILED failed"
if [[ $FAILED -ne 0 ]]; then
    echo "Failed:$FAILED_NAMES"
    exit 1
fi
