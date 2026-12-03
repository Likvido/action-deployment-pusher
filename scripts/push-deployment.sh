#!/usr/bin/env bash
# Updates the image in a deployment file in the GitOps repository. Inputs come in as PUSHER_* environment variables.
set -e

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

init_response_files
trap cleanup_response_files EXIT

# Convert GitHub App private key from base64 to PEM format
GITHUB_APP_PRIVATE_KEY=$(echo "${PUSHER_GITHUB_APP_PRIVATE_KEY}" | base64 --decode)

# Extract repo owner and name from URL
REPO_URL="${PUSHER_REPO_URL}"
REPO_PATH=${REPO_URL#https://github.com/}
REPO_PATH=${REPO_PATH%.git}
REPO_OWNER=$(echo "$REPO_PATH" | cut -d'/' -f1)
REPO_NAME=$(echo "$REPO_PATH" | cut -d'/' -f2)

echo "Repository: $REPO_OWNER/$REPO_NAME"

# Generate JWT and get installation token
JWT=$(generate_jwt "${PUSHER_GITHUB_APP_ID}")
INSTALLATION_TOKEN=$(fetch_installation_token "$JWT" "${PUSHER_INSTALLATION_ID}") || INSTALLATION_TOKEN=""

# Check if the INSTALLATION_TOKEN is empty
if [[ -z "$INSTALLATION_TOKEN" || "$INSTALLATION_TOKEN" == "null" ]]; then
    echo "Failed to obtain a valid installation token."
    exit 1
fi
echo "::add-mask::${INSTALLATION_TOKEN}"

# Determine deployment file path
if [[ -n "${PUSHER_DEPLOYMENT_FILE}" ]]; then
    # Use the provided deployment file path
    DEPLOYMENT_FILE_PATH="${PUSHER_DEPLOYMENT_FILE}"
    echo "Using provided deployment file path: $DEPLOYMENT_FILE_PATH"
else
    # Define the directory path
    DEPLOYMENT_DIR_PATH="${PUSHER_ENVIRONMENT}/apps/${PUSHER_NAMESPACE}/${PUSHER_APP_NAME}"
    echo "The deployment path is: $DEPLOYMENT_DIR_PATH"

    # Define the file paths
    DEPLOYMENT_FILE_PATH="$DEPLOYMENT_DIR_PATH/deployment.yaml"
    PLACEHOLDER_FILE_PATH="$DEPLOYMENT_DIR_PATH/add-deployment-here.txt"
    CRONJOB_FILE_PATH="$DEPLOYMENT_DIR_PATH/fake-cronjob.yaml"
fi

# A read that fails for another reason than 404 stops the deploy, so a failed read never becomes a placeholder.
deployment_rc=0
file_exists_via_api "$DEPLOYMENT_FILE_PATH" "$INSTALLATION_TOKEN" || deployment_rc=$?
if [[ $deployment_rc -eq 2 ]]; then
    echo "::error::Could not read $DEPLOYMENT_FILE_PATH: $(stop_reason)."
    exit 1
fi
if [[ $deployment_rc -eq 1 && -n "${PUSHER_DEPLOYMENT_FILE}" ]]; then
    echo "Error: The specified deployment file does not exist in the repository."
    exit 1
fi

if [[ $deployment_rc -eq 0 ]]; then
    # The current deployment file content, from the read above
    current_content="$FILE_CONTENT"

    # Count documents in the YAML file
    last_index=$(echo "$current_content" | yq document_index | tail -n1)
    doc_count=$((last_index + 1))
    echo "The file contains $doc_count documents"

    # Process each document
    updated_content=""
    for ((doc_index=0; doc_index<doc_count; doc_index++)); do
        # Extract document
        doc=$(echo "$current_content" | yq eval "select(document_index == $doc_index)")

        # Get the kind
        kind=$(echo "$doc" | yq eval ".kind")
        echo "Document $((doc_index + 1)) is a $kind"

        # Update the image based on kind
        case "$kind" in
            "CronJob")
                echo "Updating image tag for cron job to: ${PUSHER_NEW_IMAGE_NAME}"
                doc=$(echo "$doc" | yq eval ".spec.jobTemplate.spec.template.spec.containers[0].image = \"${PUSHER_NEW_IMAGE_NAME}\"")
                ;;
            "Deployment"|"Job")
                echo "Updating image tag for $kind to: ${PUSHER_NEW_IMAGE_NAME}"
                doc=$(echo "$doc" | yq eval ".spec.template.spec.containers[0].image = \"${PUSHER_NEW_IMAGE_NAME}\"")
                ;;
            "ScaledJob")
                echo "Updating image tag for ScaledJob to: ${PUSHER_NEW_IMAGE_NAME}"
                doc=$(echo "$doc" | yq eval ".spec.jobTargetRef.template.spec.containers[0].image = \"${PUSHER_NEW_IMAGE_NAME}\"")
                ;;
        esac

        # Append to updated content with document separator
        if [[ -z "$updated_content" ]]; then
            updated_content="$doc"
        else
            updated_content="${updated_content}"$'\n---\n'"$doc"
        fi
    done

    # Update the deployment file
    if ! update_or_create_file_via_api "$DEPLOYMENT_FILE_PATH" "$updated_content" "$INSTALLATION_TOKEN"; then
        echo "Error: Failed to update deployment file"
        exit 1
    fi
else
    # Update or create add-deployment-here.txt with the new image name
    echo "Adding placeholder file at: $PLACEHOLDER_FILE_PATH"
    placeholder_content="${PUSHER_NEW_IMAGE_NAME}"

    if ! update_or_create_file_via_api "$PLACEHOLDER_FILE_PATH" "$placeholder_content" "$INSTALLATION_TOKEN"; then
        echo "Error: Failed to create placeholder file"
        exit 1
    fi
fi

# Check if the CRONJOB_FILE_PATH variable has been set
if [[ -n "$CRONJOB_FILE_PATH" ]]; then
    # Then check if the fake-cronjob.yaml exists. Its update is best effort, as before.
    cronjob_rc=0
    file_exists_via_api "$CRONJOB_FILE_PATH" "$INSTALLATION_TOKEN" || cronjob_rc=$?
    if [[ $cronjob_rc -eq 2 ]]; then
        echo "::warning::Could not read $CRONJOB_FILE_PATH, so its annotation was not updated."
    elif [[ $cronjob_rc -eq 0 ]]; then
        echo "Updating annotation in fake cron job at: $CRONJOB_FILE_PATH"

        cronjob_content="$FILE_CONTENT"

        # Update the annotation
        updated_cronjob=$(echo "$cronjob_content" | yq e '.metadata.annotations."app.likvido.com/last-updated-image" = "'"${PUSHER_NEW_IMAGE_NAME}"'"' -)

        # Update the file (ignore failures as per original)
        update_or_create_file_via_api "$CRONJOB_FILE_PATH" "$updated_cronjob" "$INSTALLATION_TOKEN" || true
    fi
fi

echo "Deployment file updated successfully"
