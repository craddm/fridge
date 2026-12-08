#!/usr/bin/env bash
# Check the Harbor robot account and proxy-project access on a deployed access cluster.
#
# Run from infra/fridge/access-cluster after `pulumi up`, with the stack selected:
#
#   tests/check_harbor_robot.sh [image]
#
# image is a Docker Hub repository and tag to pull through the proxy cache,
# default library/busybox:1.37. Pulls are checked with the registry API (a
# manifest fetch), so Docker isn't needed and nothing is downloaded but the manifest.
#
# Checks:
#   1. The harbor-config-job completed
#   2. The robot account logs in (Harbor issues its token to the robot, and only
#      an anonymous one for a wrong secret) and can pull through proxy-docker.io
#   3. The robot account can pull with Basic auth alone, without a token. The
#      isolated cluster's nodes log in this way, through a header in hosts.toml
#   4. A wrong robot secret is refused (only checked when the projects are private)
#   5. An anonymous pull is allowed or refused, matching harbor_public_proxy_projects
#
# Needs: pulumi, kubectl, curl, jq

# No `set -u`: macOS bash 3.2 treats empty arrays as unset
set -o pipefail

IMAGE="${1:-library/busybox:1.37}"
REPOSITORY="proxy-docker.io/${IMAGE%%:*}"
TAG="${IMAGE##*:}"

failures=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }

for tool in pulumi kubectl curl jq; do
    command -v "$tool" > /dev/null || { echo "$tool is not installed" >&2; exit 2; }
done

output() { pulumi stack output "$1" --show-secrets 2> /dev/null; }

HARBOR_FQDN=$(output harbor_fqdn)
ROBOT_USERNAME=$(output harbor_robot_username)
ROBOT_SECRET=$(output harbor_robot_secret)
if [ -z "$HARBOR_FQDN" ] || [ -z "$ROBOT_USERNAME" ] || [ -z "$ROBOT_SECRET" ]; then
    echo "The stack doesn't export harbor_fqdn, harbor_robot_username and harbor_robot_secret." >&2
    echo "Deploy the access cluster with the robot account changes first." >&2
    exit 2
fi

PUBLIC=$(pulumi config get harbor_public_proxy_projects 2> /dev/null || echo true)
CONTEXT=$(pulumi config get kubernetes:context 2> /dev/null || true)

# Trust the staging or development CA if the stack exports one
CURL_TLS=()
CA_BUNDLE=$(output harbor_ca_bundle)
if [ -n "$CA_BUNDLE" ]; then
    CA_FILE=$(mktemp)
    trap 'rm -f "$CA_FILE"' EXIT
    printf '%s\n' "$CA_BUNDLE" > "$CA_FILE"
    CURL_TLS=(--cacert "$CA_FILE")
fi

echo "Harbor: https://$HARBOR_FQDN"
echo "Robot: $ROBOT_USERNAME"
echo "Image: $REPOSITORY:$TAG"
echo "harbor_public_proxy_projects: $PUBLIC"
echo

# 1. Config job
KUBECTL=(kubectl -n harbor)
[ -n "$CONTEXT" ] && KUBECTL+=(--context "$CONTEXT")
job_status=$("${KUBECTL[@]}" get job harbor-config-job \
    -o jsonpath='{.status.succeeded}/{.status.failed}' 2> /dev/null)
if [ "${job_status%%/*}" = "1" ]; then
    pass "harbor-config-job succeeded"
else
    fail "harbor-config-job has not succeeded (succeeded/failed: ${job_status:-not found}). Its logs:"
    "${KUBECTL[@]}" logs job/harbor-config-job --tail=30 2>&1 | sed 's/^/    /'
fi

# Registry token service, from the WWW-Authenticate challenge on /v2/
challenge=$(curl -sS "${CURL_TLS[@]}" -o /dev/null -D - "https://$HARBOR_FQDN/v2/" \
    | tr -d '\r' | grep -i '^www-authenticate:')
REALM=$(printf '%s' "$challenge" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')
SERVICE=$(printf '%s' "$challenge" | sed -n 's/.*service="\([^"]*\)".*/\1/p')
if [ -z "$REALM" ]; then
    echo "Could not reach the registry at https://$HARBOR_FQDN/v2/" >&2
    exit 2
fi

# manifest_status [user:password]
# Gets a pull token (anonymously if no credentials) and fetches the image
# manifest with it. Prints the HTTP status of the manifest fetch, or of the
# token request if that is refused
manifest_status() {
    local auth=()
    [ -n "${1:-}" ] && auth=(-u "$1")
    local token_response token status
    token_response=$(curl -sS "${CURL_TLS[@]}" "${auth[@]}" -w '\n%{http_code}' \
        --get "$REALM" \
        --data-urlencode "service=$SERVICE" \
        --data-urlencode "scope=repository:$REPOSITORY:pull")
    status=${token_response##*$'\n'}
    if [ "$status" != "200" ]; then
        echo "$status"
        return
    fi
    token=$(printf '%s' "${token_response%$'\n'*}" | jq -r '.token // empty')
    curl -sS "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' \
        -H "Authorization: Bearer $token" \
        -H 'Accept: application/vnd.oci.image.index.v1+json' \
        -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
        -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
        -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
        "https://$HARBOR_FQDN/v2/$REPOSITORY/manifests/$TAG"
}

# token_subject user:password
# Prints who Harbor issued a pull token to: the `sub` claim of the JWT, which is
# empty for an anonymous token. Harbor treats wrong credentials as anonymous
# rather than refusing them, so this is what shows that a login really worked
token_subject() {
    local payload
    payload=$(curl -sS "${CURL_TLS[@]}" -u "$1" \
        --get "$REALM" \
        --data-urlencode "service=$SERVICE" \
        --data-urlencode "scope=repository:$REPOSITORY:pull" \
        | jq -r '.token // empty' | cut -d. -f2 | tr '_-' '/+')
    # Restore the base64 padding that JWTs leave off
    while [ $((${#payload} % 4)) -ne 0 ]; do payload="$payload="; done
    printf '%s' "$payload" | jq -Rr '@base64d | fromjson | .sub // empty' 2> /dev/null
}

# 2. Robot login and pull
subject=$(token_subject "$ROBOT_USERNAME:$ROBOT_SECRET")
if [ "$subject" = "$ROBOT_USERNAME" ]; then
    pass "robot account logs in (token issued to $subject)"
else
    fail "robot account login: token issued to '${subject:-anonymous}' (expected $ROBOT_USERNAME)"
fi
status=$(manifest_status "$ROBOT_USERNAME:$ROBOT_SECRET")
if [ "$status" = "200" ]; then
    pass "robot account can pull $REPOSITORY:$TAG"
else
    fail "robot account pull returned HTTP $status (expected 200)"
fi
subject=$(token_subject "$ROBOT_USERNAME:not-the-secret")
if [ -z "$subject" ]; then
    pass "a wrong robot secret gets only an anonymous token"
else
    fail "a wrong robot secret got a token issued to $subject (expected anonymous)"
fi

# 3. Robot pull with Basic auth, as containerd sends it from hosts.toml
# While the projects are public this passes even if the login fails, as Harbor
# then treats the request as anonymous. It is only conclusive when they are private
status=$(curl -sS "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' \
    -u "$ROBOT_USERNAME:$ROBOT_SECRET" \
    -H 'Accept: application/vnd.oci.image.index.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
    "https://$HARBOR_FQDN/v2/$REPOSITORY/manifests/$TAG")
if [ "$status" = "200" ]; then
    if [ "$PUBLIC" = "true" ]; then
        pass "robot account can pull with Basic auth (not conclusive while the projects are public)"
    else
        pass "robot account can pull with Basic auth"
    fi
else
    fail "robot account pull with Basic auth returned HTTP $status (expected 200)"
fi

# 4. Wrong secret
# Harbor treats a request with wrong credentials as anonymous rather than
# rejecting it, so this only shows anything when anonymous pulls are refused
status=$(manifest_status "$ROBOT_USERNAME:not-the-secret")
if [ "$PUBLIC" = "true" ]; then
    echo "SKIP: wrong robot secret (HTTP $status). Harbor treats it as anonymous, which public projects allow"
elif [ "$status" = "401" ] || [ "$status" = "403" ]; then
    pass "a wrong robot secret is refused (HTTP $status)"
else
    fail "a wrong robot secret returned HTTP $status (expected 401 or 403)"
fi

# 5. Anonymous pull
status=$(manifest_status)
if [ "$PUBLIC" = "true" ]; then
    if [ "$status" = "200" ]; then
        pass "anonymous pull allowed, as the proxy projects are public"
    else
        fail "anonymous pull returned HTTP $status, but the proxy projects should be public (expected 200)"
    fi
else
    if [ "$status" = "401" ] || [ "$status" = "403" ]; then
        pass "anonymous pull refused (HTTP $status), as the proxy projects are private"
    else
        fail "anonymous pull returned HTTP $status, but the proxy projects should be private (expected 401 or 403)"
    fi
fi

echo
if [ "$failures" -eq 0 ]; then
    echo "All checks passed."
else
    echo "$failures check(s) failed."
    exit 1
fi
