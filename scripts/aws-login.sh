#!/usr/bin/env bash
# Obtain AWS credentials through saml2aws.
#
# saml2aws writes a short-lived access key, secret and session token into
# ~/.aws/credentials under the profile named in ~/.saml2aws (default: default).
# Terraform and the AWS CLI then use that profile normally.
#
# Usage:
#   ./scripts/aws-login.sh              # log in and verify
#   AWS_REGION=us-west-2 ./scripts/aws-login.sh
#
# The configured MFA method is a push notification, so expect to approve the
# login on your phone.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require saml2aws
require aws

if aws sts get-caller-identity --profile "${AWS_PROFILE_NAME}" >/dev/null 2>&1; then
    log "existing credentials for profile '${AWS_PROFILE_NAME}' are still valid"
else
    log "logging in with saml2aws (approve the push notification if prompted)"
    saml2aws login --force --profile "${AWS_PROFILE_NAME}"
fi

# saml2aws does not always set a region on the profile, and an unset region
# makes both Terraform and the CLI fail in unhelpful ways.
aws configure set region "${AWS_REGION}" --profile "${AWS_PROFILE_NAME}"

aws sts get-caller-identity --profile "${AWS_PROFILE_NAME}" --output table

cat <<EOF

Region is set to ${AWS_REGION} for profile '${AWS_PROFILE_NAME}'.
Credentials are short lived; rerun this script when you see ExpiredToken.
EOF
