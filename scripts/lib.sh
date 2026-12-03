#!/usr/bin/env bash
# Functions used by push-deployment.sh. Kept in their own file so the tests can source them with a stubbed curl.

GITHUB_API="${GITHUB_API_URL:-https://api.github.com}"
PUSH_MAX_ATTEMPTS="${PUSH_MAX_ATTEMPTS:-20}"
READ_MAX_ATTEMPTS="${READ_MAX_ATTEMPTS:-5}"

# Status, body and headers of the last github_request call.
RESPONSE_DIR=""
RESPONSE_STATUS=""
RESPONSE_CURL_RC=0
RESPONSE_BODY_FILE=""
RESPONSE_HEADERS_FILE=""

init_response_files() {
    RESPONSE_DIR=$(mktemp -d)
    RESPONSE_BODY_FILE="$RESPONSE_DIR/body"
    RESPONSE_HEADERS_FILE="$RESPONSE_DIR/headers"
}

cleanup_response_files() {
    if [[ -n "$RESPONSE_DIR" ]]; then
        rm -rf "$RESPONSE_DIR"
    fi
}

# github_request METHOD URL AUTH_HEADER [JSON_BODY]
# Sets RESPONSE_STATUS ("000" when there was no HTTP response) and RESPONSE_CURL_RC. Never fails, so it is safe
# under set -e. The request, and so the auth header, is never logged.
github_request() {
    local method=$1 url=$2 auth=$3 data=${4-}
    if [[ -z "$RESPONSE_DIR" ]]; then
        init_response_files
    fi
    : > "$RESPONSE_BODY_FILE"
    : > "$RESPONSE_HEADERS_FILE"

    local args=(-s -S -X "$method"
        -H "$auth"
        -H "Accept: application/vnd.github+json"
        -o "$RESPONSE_BODY_FILE"
        -D "$RESPONSE_HEADERS_FILE"
        -w '%{http_code}')
    if [[ -n "$data" ]]; then
        args+=(-d "$data")
    fi

    RESPONSE_CURL_RC=0
    RESPONSE_STATUS=$(curl "${args[@]}" "$url") || RESPONSE_CURL_RC=$?
    # A transfer cut off after the status line leaves a status but an incomplete body: treat it as no response.
    if [[ $RESPONSE_CURL_RC -ne 0 ]] || ! [[ "$RESPONSE_STATUS" =~ ^[0-9]{3}$ ]]; then
        RESPONSE_STATUS="000"
    fi
}

response_message() {
    jq -r '.message // empty' "$RESPONSE_BODY_FILE" 2>/dev/null || true
}

# Logs the status, message, body and rate-limit headers of the last response.
log_failed_response() {
    local context=$1
    if [[ "$RESPONSE_STATUS" == "000" ]]; then
        echo "$context: no HTTP response from GitHub (curl exit code $RESPONSE_CURL_RC)."
        return 0
    fi

    local message headers
    message=$(response_message)
    echo "$context: GitHub answered HTTP $RESPONSE_STATUS${message:+: $message}"
    echo "Response body: $({ jq -c . "$RESPONSE_BODY_FILE" 2>/dev/null || cat "$RESPONSE_BODY_FILE"; } | head -c 2000 | tr '\r\n' '  ')"
    headers=$(tr -d '\r' < "$RESPONSE_HEADERS_FILE" | grep -i -E '^(retry-after|x-ratelimit-[a-z-]+|x-github-request-id):' || true)
    if [[ -n "$headers" ]]; then
        echo "Response headers:"
        echo "$headers" | sed 's/^/  /'
    fi
}

# True when a new attempt can succeed: no response, 5xx, 409 (the file changed since we read it) or a 422 about
# the file SHA. 403 and 429 are GitHub refusing us, often a rate limit, and more requests only make that worse.
is_retryable_response() {
    case "$RESPONSE_STATUS" in
        000 | 5?? | 409) return 0 ;;
        422) response_message | grep -qi 'sha' ;;
        *) return 1 ;;
    esac
}

# Why the last response ends the push without another attempt.
stop_reason() {
    case "$RESPONSE_STATUS" in
        403 | 429) echo "GitHub refused the request with HTTP $RESPONSE_STATUS, often a rate limit; more requests would only make it last longer" ;;
        2??) echo "GitHub's HTTP $RESPONSE_STATUS answer could not be used, see the lines above" ;;
        *)
            if is_retryable_response; then
                echo "the last attempt failed too, see the lines above"
            else
                echo "GitHub answered HTTP $RESPONSE_STATUS, and a new attempt will not change that"
            fi
            ;;
    esac
}

retry_delay() {
    echo $((1 + RANDOM % 10))
}

contents_url() {
    echo "${GITHUB_API}/repos/${REPO_OWNER}/${REPO_NAME}/contents/$1"
}

generate_jwt() {
    local app_id=$1
    local now iat exp header payload signed_header signed_payload signature
    now=$(date +%s)
    iat=$((now - 60))
    exp=$((now + 600))
    header='{"typ":"JWT","alg":"RS256"}'
    payload="{\"iat\":${iat},\"exp\":${exp},\"iss\":\"${app_id}\"}"

    signed_header=$(echo -n "${header}" | openssl base64 -e -A | tr '+/' '-_' | tr -d '=')
    signed_payload=$(echo -n "${payload}" | openssl base64 -e -A | tr '+/' '-_' | tr -d '=')
    signature=$(echo -n "${signed_header}.${signed_payload}" | openssl dgst -sha256 -sign <(echo "${GITHUB_APP_PRIVATE_KEY}") | openssl base64 -e -A | tr '+/' '-_' | tr -d '=')

    echo "${signed_header}.${signed_payload}.${signature}"
}

# Prints the installation token. Runs in a command substitution, so it logs to stderr.
fetch_installation_token() {
    local jwt=$1 installation_id=$2
    github_request POST "${GITHUB_API}/app/installations/${installation_id}/access_tokens" "Authorization: Bearer ${jwt}"
    if [[ "$RESPONSE_STATUS" != "201" ]]; then
        log_failed_response "Fetching the installation token" >&2
        return 1
    fi
    jq -r '.token // empty' "$RESPONSE_BODY_FILE"
    : > "$RESPONSE_BODY_FILE"
}

# get_file_via_api PATH TOKEN: one read of the file on main.
# Returns 0 when found (sets FILE_SHA and FILE_CONTENT), 1 when GitHub answers 404, 2 on a failure a new attempt
# will not fix, 3 on a failure worth retrying.
get_file_via_api() {
    local file_path=$1 token=$2
    FILE_SHA=""
    FILE_CONTENT=""
    github_request GET "$(contents_url "$file_path")?ref=main" "Authorization: token ${token}"

    case "$RESPONSE_STATUS" in
        200)
            FILE_SHA=$(jq -r '.sha // empty' "$RESPONSE_BODY_FILE" 2>/dev/null) || FILE_SHA=""
            if [[ -z "$FILE_SHA" ]]; then
                echo "Reading $file_path: GitHub answered HTTP 200 without a file SHA."
                return 2
            fi
            if ! FILE_CONTENT=$(jq -r '.content // empty' "$RESPONSE_BODY_FILE" | base64 -d); then
                echo "Reading $file_path: could not decode the file content."
                return 2
            fi
            return 0
            ;;
        404)
            return 1
            ;;
    esac

    log_failed_response "Reading $file_path"
    if is_retryable_response; then
        return 3
    fi
    return 2
}

# file_exists_via_api PATH TOKEN: returns 0 when the file exists (FILE_SHA and FILE_CONTENT are set), 1 when it
# does not, 2 when GitHub's answer does not tell.
file_exists_via_api() {
    local file_path=$1 token=$2
    local attempt=1 rc delay
    while true; do
        rc=0
        get_file_via_api "$file_path" "$token" || rc=$?
        if [[ $rc -ne 3 ]]; then
            return $rc
        fi
        if [[ $attempt -ge $READ_MAX_ATTEMPTS ]]; then
            echo "Reading $file_path failed after $attempt attempts, giving up."
            return 2
        fi
        delay=$(retry_delay)
        echo "Reading $file_path failed, retrying in $delay seconds..."
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}

build_request_body() {
    local encoded_content=$1 sha=$2
    jq -n \
        --arg msg "Update ${PUSHER_APP_NAME} in the ${PUSHER_ENVIRONMENT} environment to ${PUSHER_NEW_IMAGE_NAME}" \
        --arg content "$encoded_content" \
        --arg sha "$sha" \
        --arg branch "main" \
        '{
            message: $msg,
            content: $content,
            branch: $branch,
            committer: {
                name: "Likvido Deployment Pusher",
                email: "sp+deployment-pusher@likvido.com"
            }
        } + (if $sha == "" then {} else {sha: $sha} end)'
}

# update_or_create_file_via_api PATH CONTENT TOKEN: writes the file on main. Retries only failures a new attempt
# can fix; returns 1 at once on any other failure, such as 403 or 429.
update_or_create_file_via_api() {
    local file_path=$1 new_content=$2 token=$3
    local attempt=1 rc delay encoded_content request_body
    encoded_content=$(echo -n "$new_content" | base64 -w 0)

    while true; do
        echo "Attempt $attempt of $PUSH_MAX_ATTEMPTS"

        # A 404 means the file is new and is created without a SHA.
        rc=0
        get_file_via_api "$file_path" "$token" || rc=$?
        if [[ $rc -eq 2 ]]; then
            echo "::error::Push of $file_path stopped while reading the current file: $(stop_reason)."
            return 1
        fi

        if [[ $rc -ne 3 ]]; then
            request_body=$(build_request_body "$encoded_content" "$FILE_SHA")
            github_request PUT "$(contents_url "$file_path")" "Authorization: token ${token}" "$request_body"
            if [[ "$RESPONSE_STATUS" == "200" || "$RESPONSE_STATUS" == "201" ]]; then
                echo "Push successful."
                return 0
            fi
            log_failed_response "Pushing $file_path"
            if ! is_retryable_response; then
                echo "::error::Push of $file_path stopped: $(stop_reason)."
                return 1
            fi
        fi

        if [[ $attempt -ge $PUSH_MAX_ATTEMPTS ]]; then
            echo "::error::Push of $file_path failed after $PUSH_MAX_ATTEMPTS attempts, giving up. Last answer: HTTP $RESPONSE_STATUS."
            return 1
        fi

        delay=$(retry_delay)
        echo "Push failed, retrying in $delay seconds..."
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}
