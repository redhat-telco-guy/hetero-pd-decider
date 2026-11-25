#!/usr/bin/env bash
# Run the strict-decode-only demonstration test on the OCP cluster.
# This test shows how the full hetero-pd-decider handles the scenario
# elevran raised in Point 3 of the PR #4036 review.
#
# Usage: bash test-strict-decode-on-cluster.sh
set -euo pipefail

NS="${NS:-hetero-pd-aws}"
REPO="https://github.com/redhat-telco-guy/hetero-pd-decider.git"
BRANCH="${BRANCH:-main}"
IMAGE="docker.io/library/golang:1.27.3"
POD="strict-decode-test-$(date +%s)"

cd "$(dirname "$0")"

echo "=== Generating patch from local changes ==="
PATCH_B64=$(git diff HEAD -- plugin/src/hetero/decide_strict_decode_test.go | base64)
echo "Patch generated ($(echo "$PATCH_B64" | wc -c | tr -d ' ') bytes base64)"

echo ""
echo "=== Running strict-decode demonstration test on cluster ==="
echo "Starting pod $POD in namespace $NS..."
echo ""

oc run "$POD" --rm -i --restart=Never \
  --image="$IMAGE" \
  -n "$NS" \
  --command -- bash -c "
set -e
echo '--- cloning repo ---'
git clone -q -b $BRANCH $REPO /src
cd /src/plugin

echo \"HEAD: \$(git log --oneline -1)\"
echo ''

echo '--- applying test patch ---'
cd /src
echo '$PATCH_B64' | base64 -d > /tmp/strict-decode.patch
git apply /tmp/strict-decode.patch
git diff --stat
echo ''

cd /src/plugin
echo '--- go mod download ---'
go mod download
echo ''

echo '--- go vet ---'
go vet ./src/hetero/...
echo 'go vet: OK'
echo ''

echo '=== Test 1: Strict decode-only with no compatible prefill ==='
echo 'Shows Decision{Remote:false, Reason:\"no-compatible-prefill\"}'
echo 'across all three strategies (auto, model, guarded-stock)'
echo ''
go test -count=1 -v -run TestDecideStrictDecodeOnlyNoCompatiblePrefill ./src/hetero/... 2>&1
echo ''

echo '=== Test 2: Strict decode vs prefill-decode contrast ==='
echo 'Shows: incompatible → no-compatible-prefill, compatible peer → splits,'
echo 'approved pair → overrides key mismatch'
echo ''
go test -count=1 -v -run TestDecideStrictDecodeVsPrefillDecode ./src/hetero/... 2>&1
echo ''

echo '=== All strict-decode demonstration tests complete ==='
"

echo ""
echo "=== Done (nothing was committed or pushed) ==="
