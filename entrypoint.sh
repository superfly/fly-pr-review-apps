#!/bin/ash -l
# shellcheck shell=dash

set -e

if [ -n "$INPUT_PATH" ]; then
  # Allow user to change directories in which to run Fly commands.
  cd "$INPUT_PATH" || exit
fi

# Support both pull_request (.number) and issue_comment (.issue.number) events
PR_NUMBER=$(jq -r '.number // .issue.number' /github/workflow/event.json)
case "$PR_NUMBER" in
  ''|*[!0-9]*)
    echo "Could not determine PR number. This action supports pull_request and issue_comment events."
    exit 1
    ;;
esac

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

case "-$app-" in
  *"-pr-$PR_NUMBER-"*) ;;
  *)
    echo "For safety, this action requires the app's name to contain pr-$PR_NUMBER as a hyphen-separated component."
    exit 1
    ;;
esac

# Split a Fly token the way flyctl does into fly_macaroons (fm1r_, fm1a_, fm2_)
# and fly_others (OAuth and personal access tokens). The token may already
# carry a "FlyV1" or "Bearer" scheme and may be a comma-separated list.
fly_split_tokens() {
  tokens=$(printf '%s' "$1" | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  while :; do
    case "$tokens" in
      [Bb][Ee][Aa][Rr][Ee][Rr]\ * | [Ff][Ll][Yy][Vv]1\ *)
        tokens=$(printf '%s' "${tokens#* }" | sed -e 's/^[[:space:]]*//')
        ;;
      *) break ;;
    esac
  done
  fly_macaroons=""
  fly_others=""
  old_ifs=$IFS
  IFS=,
  set -f
  for tok in $tokens; do
    tok=$(printf '%s' "$tok" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$tok" in
      fm1r_* | fm1a_* | fm2_*) fly_macaroons="${fly_macaroons:+$fly_macaroons,}$tok" ;;
      *) fly_others="${fly_others:+$fly_others,}$tok" ;;
    esac
  done
  set +f
  IFS=$old_ifs
}

# Print the HTTP status of the Machines API lookup of $app, authenticating
# with the Authorization header value in $1. The header goes to curl on stdin
# so the token never appears on a command line.
fly_app_status() {
  printf 'Authorization: %s' "$1" |
    curl -s -o /dev/null --max-time 30 --retry 3 -w '%{http_code}' -H @- "$fly_api/v1/apps/$app"
}

# PR was closed - remove the Fly app if one exists and exit.
if [ "$EVENT_TYPE" = "closed" ]; then
  if flyctl apps destroy "$app" -y; then
    exit 0
  fi

  fly_token="${FLY_ACCESS_TOKEN:-$FLY_API_TOKEN}"
  if [ -z "$fly_token" ]; then
    # Closes of fork and Dependabot PRs run without secrets, so the destroy
    # fails and there is no token to check the app with. Keep the step green,
    # as before, but say that an app may be left behind.
    echo "::warning::FLY_API_TOKEN is not set, so app $app could not be destroyed or checked. If this pull request deployed a review app, destroy it manually."
    exit 0
  fi

  # The destroy failed. Ask the Machines API whether the app exists and decide
  # from the HTTP status alone: only a 404 means there is nothing left to
  # destroy. Anything else (the app is still there, auth or network errors)
  # fails the step, because the app may still be running.
  case "$app" in
    *[!a-z0-9-]*)
      # Not a valid Fly app name, and not safe to put in a URL path.
      echo "::error::Failed to destroy app $app."
      exit 1
      ;;
  esac
  # Like flyctl, use only the scheme and host of FLY_FLAPS_BASE_URL.
  fly_api=$(printf '%s' "${FLY_FLAPS_BASE_URL:-https://api.machines.dev}" | sed -e 's#^\([a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]*\).*#\1#')
  fly_split_tokens "$fly_token"
  if [ -n "$fly_macaroons" ]; then
    status=$(fly_app_status "FlyV1 $fly_macaroons") || status=000
    # flyctl can refresh a stale macaroon discharge using an OAuth token from
    # the same list; fall back to that token before giving up.
    if [ "$status" = "401" ] && [ -n "$fly_others" ]; then
      status=$(fly_app_status "Bearer $fly_others") || status=000
    fi
  else
    status=$(fly_app_status "Bearer $fly_others") || status=000
  fi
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
  # flyctl prints the new DATABASE_URL, password included, on a successful
  # attach. Redact the password so it does not end up in the workflow log.
  flyctl postgres attach "$INPUT_POSTGRES" --app "$app" 2>&1 |
    sed -e 's#\(://[^:/@[:space:]]*\):[^@[:space:]]*@#\1:***@#g' || true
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
