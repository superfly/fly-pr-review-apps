#!/bin/ash -l
# shellcheck shell=dash

set -e

if [ -n "$INPUT_PATH" ]; then
  # Allow user to change directories in which to run Fly commands.
  cd "$INPUT_PATH" || exit
fi

# Support both pull_request (.number) and issue_comment (.issue.number) events
PR_NUMBER=$(jq -r '.number // .issue.number' /github/workflow/event.json)
if [ -z "$PR_NUMBER" ] || [ "$PR_NUMBER" = "null" ]; then
  echo "Could not determine PR number. This action supports pull_request and issue_comment events."
  exit 1
fi

GITHUB_REPOSITORY_NAME=${GITHUB_REPOSITORY#"$GITHUB_REPOSITORY_OWNER"/}
EVENT_TYPE=$(jq -r .action /github/workflow/event.json)

# Default the Fly app name to pr-{number}-{repo_owner}-{repo_name}
app="${INPUT_NAME:-pr-$PR_NUMBER-$GITHUB_REPOSITORY_OWNER-$GITHUB_REPOSITORY_NAME}"
# Change underscores to hyphens.
# shellcheck disable=SC3060
app="${app//_/-}"
# Change to lower case
app=$(echo "$app" | tr '[:upper:]' '[:lower:]')
region="${INPUT_REGION:-${FLY_REGION:-iad}}"
org="${INPUT_ORG:-${FLY_ORG:-personal}}"
image="$INPUT_IMAGE"
config="${INPUT_CONFIG:-fly.toml}"

if ! printf '%s' "$app" | grep -q "$PR_NUMBER"; then
  echo "For safety, this action requires the app's name to contain the PR number."
  exit 1
fi

# Print the Authorization header value flyctl would send to the Machines API
# for the given token: macaroons (fm1r_, fm1a_, fm2_) go under the FlyV1 scheme,
# anything else under Bearer. The token may already carry a scheme and may be a
# comma-separated list.
fly_auth_header() {
  tokens=$(printf '%s' "$1" | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  while :; do
    case "$tokens" in
      [Bb][Ee][Aa][Rr][Ee][Rr]\ * | [Ff][Ll][Yy][Vv]1\ *)
        tokens=$(printf '%s' "${tokens#* }" | sed -e 's/^[[:space:]]*//')
        ;;
      *) break ;;
    esac
  done
  macaroons=""
  others=""
  old_ifs=$IFS
  IFS=,
  set -f
  for tok in $tokens; do
    tok=$(printf '%s' "$tok" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$tok" in
      fm1r_* | fm1a_* | fm2_*) macaroons="${macaroons:+$macaroons,}$tok" ;;
      *) others="${others:+$others,}$tok" ;;
    esac
  done
  set +f
  IFS=$old_ifs
  if [ -n "$macaroons" ]; then
    printf 'FlyV1 %s' "$macaroons"
  else
    printf 'Bearer %s' "$others"
  fi
}

# PR was closed - remove the Fly app if one exists and exit.
if [ "$EVENT_TYPE" = "closed" ]; then
  fly_token="${FLY_ACCESS_TOKEN:-$FLY_API_TOKEN}"
  if [ -z "$fly_token" ]; then
    # Closes of fork and Dependabot PRs run without secrets. Those PRs could
    # not have deployed an app either, so there is nothing to destroy.
    echo "::warning::FLY_API_TOKEN is not set, skipping destroy of app $app."
    exit 0
  fi

  if flyctl apps destroy "$app" -y; then
    exit 0
  fi

  # The destroy failed. Ask the Machines API whether the app exists and decide
  # from the HTTP status alone: only a 404 means there is nothing left to
  # destroy. Anything else (the app is still there, auth or network errors)
  # fails the step, because the app may still be running.
  api="${FLY_FLAPS_BASE_URL:-https://api.machines.dev}"
  status=$(curl -s -o /dev/null --max-time 30 -w '%{http_code}' \
    -H "Authorization: $(fly_auth_header "$fly_token")" \
    "${api%/}/v1/apps/$app") || status=000
  if [ "$status" = "404" ]; then
    echo "App $app does not exist, nothing to destroy."
    exit 0
  fi
  echo "::error::Failed to destroy app $app (app lookup returned HTTP $status). It may still exist and be running."
  exit 1
fi

# Deploy the Fly app, creating it first if needed.
if ! flyctl status --app "$app"; then
  # Backup the original config file since 'flyctl launch' messes up the [build.args] section
  cp "$config" "$config.bak"
  set -- flyctl launch --no-deploy --copy-config --name "$app" --image "$image" --region "$region" --org "$org"
  if [ -n "$INPUT_BUILD_ARGS" ]; then
    for ARG in $INPUT_BUILD_ARGS; do
      set -- "$@" --build-arg "$ARG"
    done
  fi
  if [ -n "$INPUT_BUILD_SECRETS" ]; then
    for ARG in $INPUT_BUILD_SECRETS; do
      set -- "$@" --build-secret "$ARG"
    done
  fi
  if [ -n "$INPUT_LAUNCH_OPTIONS" ]; then
    # shellcheck disable=SC2086
    set -- "$@" $INPUT_LAUNCH_OPTIONS
  fi
  "$@"
  # Restore the original config file
  cp "$config.bak" "$config"
fi

if [ -n "$INPUT_SECRETS" ]; then
  printf '%s\n' "$INPUT_SECRETS" | tr " " "\n" | flyctl secrets import --app "$app"
fi

# Attach postgres cluster to the app if specified.
if [ -n "$INPUT_POSTGRES" ]; then
  flyctl postgres attach "$INPUT_POSTGRES" --app "$app" || true
fi

# Trigger the deploy of the new version.
echo "Contents of config $config file: " && cat "$config"
if [ -n "$INPUT_VMSIZE" ]; then
  set -- flyctl deploy --config "$config" --app "$app" --regions "$region" --image "$image" --strategy immediate --ha="$INPUT_HA" --vm-size "$INPUT_VMSIZE"
  if [ -n "$INPUT_BUILD_ARGS" ]; then
    for ARG in $INPUT_BUILD_ARGS; do
      set -- "$@" --build-arg "$ARG"
    done
  fi
  if [ -n "$INPUT_BUILD_SECRETS" ]; then
    for ARG in $INPUT_BUILD_SECRETS; do
      set -- "$@" --build-secret "$ARG"
    done
  fi
  if [ -n "$INPUT_DEPLOY_OPTIONS" ]; then
    # shellcheck disable=SC2086
    set -- "$@" $INPUT_DEPLOY_OPTIONS
  fi
  "$@"
else
  set -- flyctl deploy --config "$config" --app "$app" --regions "$region" --image "$image" --strategy immediate --ha="$INPUT_HA" --vm-cpu-kind "$INPUT_CPUKIND" --vm-cpus "$INPUT_CPU" --vm-memory "$INPUT_MEMORY"
  if [ -n "$INPUT_BUILD_ARGS" ]; then
    for ARG in $INPUT_BUILD_ARGS; do
      set -- "$@" --build-arg "$ARG"
    done
  fi
  if [ -n "$INPUT_BUILD_SECRETS" ]; then
    for ARG in $INPUT_BUILD_SECRETS; do
      set -- "$@" --build-secret "$ARG"
    done
  fi
  if [ -n "$INPUT_DEPLOY_OPTIONS" ]; then
    # shellcheck disable=SC2086
    set -- "$@" $INPUT_DEPLOY_OPTIONS
  fi
  "$@"
fi

# Make some info available to the GitHub workflow.
flyctl status --app "$app" --json >status.json
hostname=$(jq -r .Hostname status.json)
appid=$(jq -r .ID status.json)
{
  echo "hostname=$hostname"
  echo "url=https://$hostname"
  echo "id=$appid"
  echo "name=$app"
} >>"$GITHUB_OUTPUT"
