#!/bin/bash
set -e

NS="hetero-pd-aws"
POD="go-build"

echo "=== Step 1: Cleaning up old pod ==="
oc delete pod $POD -n $NS --wait=false 2>/dev/null || true
sleep 5

echo "=== Step 2: Starting Go 1.27.3 pod on cluster ==="
oc run $POD --image=golang:1.27.3 -n $NS --overrides='{"spec":{"containers":[{"name":"go-build","image":"golang:1.27.3","command":["sleep","3600"],"imagePullPolicy":"Always"}]}}' --command -- sleep 3600
oc wait pod/$POD -n $NS --for=condition=Ready --timeout=300s

echo "=== Step 3: Checking Go version ==="
oc exec $POD -n $NS -- go version

echo "=== Step 4: Copying code to pod ==="
oc cp ~/Downloads/llm-d-router $POD:/workspace -n $NS

echo "=== Step 5: Building all packages ==="
oc exec $POD -n $NS -- bash -c "cd /workspace && go build ./..."

echo "=== Step 6: Running kv-compat tests ==="
oc exec $POD -n $NS -- bash -c "cd /workspace && go test -v ./pkg/epp/framework/plugins/scheduling/profilehandler/disagg/..."

echo "=== Step 7: Running go vet ==="
oc exec $POD -n $NS -- bash -c "cd /workspace && go vet ./..."

echo "=== Step 8: Cleaning up pod ==="
oc delete pod $POD -n $NS --wait=false

echo ""
echo "=== ALL PASSED — safe to push to PR ==="
