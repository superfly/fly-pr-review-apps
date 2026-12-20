#!/bin/sh
set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

cat > "$tmp/jq" <<'EOF'
#!/bin/sh
case "$2" in
  '.number // .issue.number') printf '%s\n' "$TEST_PR_NUMBER" ;;
  '.action') printf '%s\n' closed ;;
  *) exit 1 ;;
esac
EOF
cat > "$tmp/flyctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$TEST_CALLS"
EOF
chmod +x "$tmp/jq" "$tmp/flyctl"

check() {
  name=$1
  number=$2
  expected=$3
  : > "$tmp/calls"
  if PATH="$tmp:$PATH" TEST_CALLS="$tmp/calls" TEST_PR_NUMBER="$number" \
      GITHUB_REPOSITORY_OWNER=example GITHUB_REPOSITORY=example/project \
      INPUT_NAME="$name" "${TEST_SHELL:-bash}" "$repo/entrypoint.sh" > "$tmp/output" 2>&1; then
    status=0
  else
    status=$?
  fi

  if [ "$expected" = allow ]; then
    if [ "$status" -ne 0 ]; then
      cat "$tmp/output" >&2
      exit 1
    fi
    resolved=${name:-pr-$number-example-project}
    resolved=$(printf '%s' "$resolved" | tr '[:upper:]' '[:lower:]' | tr _ -)
    if [ "$(cat "$tmp/calls")" != "apps destroy $resolved -y" ]; then
      echo "Unexpected destroy call for $name" >&2
      exit 1
    fi
  elif [ "$status" -eq 0 ] || [ -s "$tmp/calls" ]; then
    echo "Unsafe name passed: $name (PR $number)" >&2
    exit 1
  fi
}

check '' 2 allow
check 'pr-2' 2 allow
check 'web-pr-2' 2 allow
check 'web-pr-2-preview' 2 allow
check 'WEB_PR_2' 2 allow
check 'web2' 2 reject
check 'web-2' 2 reject
check 'web-pr-20' 2 reject
check 'web-pr-2a' 2 reject
check 'web-pr-2' 20 reject
check 'web-pr-2' '2.*' reject

echo 'name guard passed'
