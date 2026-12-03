# Deployment Pusher

## Description

The **Deployment Pusher** GitHub Action updates a deployment file in another repository using GitHub App authentication. This action is ideal for workflows that require updating deployment configurations in a separate repository, ensuring that your continuous deployment process is streamlined and secure.

## Inputs

- `repo-url`: The GitHub repository URL to update. (**Required**)
- `environment`: The deployment environment (e.g., staging or production). (**Required**)
- `namespace`: The Kubernetes namespace for the app. (**Required**)
- `app-name`: The name of the application. (**Required**)
- `new-image-name`: The name of the new image. This is the name we will insert in the deployment file. (**Required**)
- `github-app-id`: The GitHub App ID. (**Required**)
- `github-app-private-key`: The GitHub App private key. Ensure to handle with care and use secrets. (**Required**)
- `installation-id`: The Installation ID for the GitHub App on the target repository. (**Required**)
- `deployment-file`: The path to the deployment file to update in the GitOps repo. If this is not specified, then we will calculate the path. (**Optional**)

## Usage

To use this action, add it to your workflow `.yml` file with the necessary inputs. Below is an example of how to integrate the **Deployment Pusher** action into your GitHub Actions workflow:

```yaml
jobs:
  update-deployment:
    runs-on: ubuntu-latest
    steps:
      - name: Push Deployment Update
        uses: likvido/action-deployment-pusher@v2.1
        with:
          repo-url: 'https://github.com/target-repository-owner/target-repository'
          environment: 'production'
          namespace: 'my-namespace'
          app-name: 'example-app'
          new-image-name: 'my-image-name'
          github-app-id: ${{ secrets.GITHUB_APP_ID }}
          github-app-private-key: ${{ secrets.GITHUB_APP_PRIVATE_KEY }}
          installation-id: ${{ secrets.INSTALLATION_ID }}
          deployment-file: 'path/to/deployment.yml'
```

## Important Notes

- **Security**: Store sensitive information like `github-app-private-key` and other secrets securely in GitHub Secrets.
- **Permissions**: Make sure your GitHub App has the necessary permissions to perform operations on the target repository.
- **GitHub App Authentication**: This action uses a GitHub App for authentication to ensure secure and scoped access to the target repository.

For more detailed information about creating and managing GitHub Apps, please refer to the [GitHub Developer documentation](https://developer.github.com/apps/).

## Failures

When GitHub refuses a read or a write, the step logs the HTTP status, GitHub's message, the response body and any `retry-after`, `x-ratelimit-*` and `x-github-request-id` response headers. It retries only what a new attempt can fix: no complete response, 5xx, 409 (the file changed since it was read) and 422 about the file SHA. Anything else, including 403 and 429 (GitHub's rate limits), stops at once.

Retries back off exponentially with full jitter: after attempt n the step waits a random 0 to min(60, 2 × 2^(n-1)) seconds, and at least as long as a `retry-after` header asks. A push keeps trying until 10 minutes have passed since its first attempt; the first read of a file stops after 5 attempts. A push that succeeds logs how many attempts it took and how long it waited, for example `Push successful on attempt 4, after waiting 9 seconds in total (11 seconds since the first attempt).` A failure to read or push the deployment file or the placeholder fails the step; the annotation on `fake-cronjob.yaml` stays best effort.

## Tests

`bash tests/run-tests.sh` runs the tests against a stubbed `curl`. They need `jq`, `yq` and `openssl`, and run on every pull request.

# Releasing new version

Either create the new release + new version tag directly in the Github UI, or create it like this:

1. Commit and push your changes
2. Create a new tag: `git tag -a -m "Description of this release" <version>`
3. Push the tag: `git push --follow-tags`

## Example

```
git tag -a -m "First version" v1
git push --follow-tags
```