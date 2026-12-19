#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# -gt 1 ]]; then
  echo "usage: AWS_REGION=region ./deploy.sh [new-test-username]" >&2
  exit 2
fi
: "${AWS_REGION:?Set AWS_REGION for this deployment}"
export AWS_PAGER=""
stack="${STACK_NAME:-meeting-actions}"
aws cloudformation deploy --region "$AWS_REGION" --stack-name "$stack" \
  --template-file template.yaml --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset
outputs() {
  aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$stack" \
    --query "$1" --output "$2"
}
outputs 'Stacks[0].Outputs[].[OutputKey, OutputValue]' table
if [[ $# -eq 1 ]]; then
  pool=$(outputs "Stacks[0].Outputs[?OutputKey=='UserPoolId'].OutputValue | [0]" text)
  aws cognito-idp admin-create-user --region "$AWS_REGION" --user-pool-id "$pool" \
    --username "$1" --message-action SUPPRESS >/dev/null
  # Only after creation succeeds. Avoid password literals, files and argv.
  python3 -c '
import getpass, json, sys
password = getpass.getpass("New permanent test password: ")
print(json.dumps(dict(UserPoolId=sys.argv[1], Username=sys.argv[2], Password=password, Permanent=True)))
' "$pool" "$1" | aws cognito-idp admin-set-user-password --region "$AWS_REGION" \
    --cli-input-json file:///dev/stdin
fi
