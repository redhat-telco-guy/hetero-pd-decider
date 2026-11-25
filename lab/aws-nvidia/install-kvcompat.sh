#!/usr/bin/env bash
# Build and deploy kv-compat-pd-decider (PR #4036) with rejectOnIncompatible on the cluster.
# Clones llm-d-router from GitHub — no local source needed.
#
#   oc login ... (the AWS cluster)
#   bash lab/aws-nvidia/install-kvcompat.sh 2>&1 | tee kvcompat-install.txt
#
# The existing hetero-pd-dev image and all hetero-pd configs stay untouched.
# To switch back:  the dashboard still works, or run the printed oc-patch command.
set -uo pipefail
H=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$H/../.." && pwd)
source "$H/config.env"

hr()   { printf '\n==== %s ====\n' "$1"; }
die()  { echo "STOP: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is not installed on this computer."; }
login(){ oc whoami >/dev/null 2>&1 || die "Not logged in. Run: oc login --token=... --server=https://api.<cluster>:6443"; }

need oc; login

ROUTER_REPO=${ROUTER_REPO:-https://github.com/redhat-telco-guy/llm-d-router.git}
ROUTER_BRANCH=${ROUTER_BRANCH:-kv-compat-filter}

BC_NAME=epp-kvcompat
IMAGE_TAG=kvcompat-dev
IMAGE_STREAM=llm-d-router-endpoint-picker
CONFIG_FILE=kvcompat-pd-config.yaml
REGISTRY="image-registry.openshift-image-registry.svc:5000/$NS"
CM_NAME=${RELEASE}-epp          # ConfigMap created by the Helm chart
DEPLOY=${RELEASE}-epp           # Deployment name

# ========================================================================
# Step 1: Build the EPP image on the cluster from GitHub source
# ========================================================================
hr "Preparing upload directory"
UP=$(mktemp -d)
cp "$REPO/lab/build/epp/Dockerfile.kvcompat" "$UP/Dockerfile"
echo "  repo:   $ROUTER_REPO"
echo "  branch: $ROUTER_BRANCH"

hr "Creating BuildConfig $BC_NAME (idempotent)"
oc get bc "$BC_NAME" -n "$NS" >/dev/null 2>&1 || \
  oc new-build -n "$NS" --name="$BC_NAME" --strategy=docker --binary \
    --to="$IMAGE_STREAM:$IMAGE_TAG" >/dev/null
# Pick a node for the build and set resource limits.
NODE=$(oc get nodes -l "nvidia.com/gpu.product=$L4_PRODUCT" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | head -1)
[ -n "$NODE" ] || NODE=$(oc get nodes -l "nvidia.com/gpu.product=$A10G_PRODUCT" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | head -1)
[ -n "$NODE" ] || die "No GPU node found for the build."
oc patch bc "$BC_NAME" -n "$NS" --type=merge -p \
  "{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$NODE\"},\"resources\":{\"limits\":{\"cpu\":\"${BUILD_CPU:-3}\",\"memory\":\"${BUILD_MEM:-12Gi}\"}}}}" >/dev/null
# Pass repo/branch as build args so the Dockerfile clones from GitHub.
oc patch bc "$BC_NAME" -n "$NS" --type=merge -p \
  "{\"spec\":{\"strategy\":{\"dockerStrategy\":{\"buildArgs\":[{\"name\":\"ROUTER_REPO\",\"value\":\"$ROUTER_REPO\"},{\"name\":\"ROUTER_BRANCH\",\"value\":\"$ROUTER_BRANCH\"}]}}}}" >/dev/null

hr "Building EPP from $ROUTER_BRANCH on $NODE (git clone + go vet + go test + compile)"
B=$(oc start-build "$BC_NAME" -n "$NS" --from-dir="$UP" -o name)
rm -rf "$UP"
oc logs -f "$B" -n "$NS" 2>&1 | grep -E -- '--- (PASS|FAIL)|^ok|FAIL|error|coverage|Pushing|Successfully'
for i in $(seq 1 60); do
  PH=$(oc get "$B" -n "$NS" -o jsonpath='{.status.phase}')
  case $PH in Complete|Failed|Error|Cancelled) break;; esac
  sleep 5
done
[ "$PH" = Complete ] || die "Build $PH. See: oc logs $B -n $NS"
echo "IMAGE: $IMAGE_STREAM:$IMAGE_TAG built and pushed (tests passed)"

# ========================================================================
# Step 2: Add the kvcompat config to the router ConfigMap
# ========================================================================
hr "Adding $CONFIG_FILE to ConfigMap $CM_NAME"
oc get cm "$CM_NAME" -n "$NS" >/dev/null 2>&1 || die "ConfigMap $CM_NAME not found. Is the router installed? Run install-all.sh first."
KVCOMPAT_CONFIG=$(cat "$REPO/lab/build/epp/kvcompat-epp-config.yaml")
ESCAPED=$(python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))' <<< "$KVCOMPAT_CONFIG")
oc patch cm "$CM_NAME" -n "$NS" --type=merge -p "{\"data\":{\"$CONFIG_FILE\":$ESCAPED}}"
echo "  added $CONFIG_FILE to ConfigMap $CM_NAME"

# ========================================================================
# Step 3: Switch EPP to the kvcompat image and config
# ========================================================================
hr "Switching EPP to $IMAGE_TAG image and $CONFIG_FILE"
# Read current args, replace --config-file value, ensure required flags exist.
ARGS=$(oc get deploy "$DEPLOY" -n "$NS" \
  -o jsonpath='{.spec.template.spec.containers[?(@.name=="epp")].args}')
NEW_ARGS=$(python3 -c '
import sys, json
args = json.loads(sys.argv[1])
# Replace --config-file value
for i, a in enumerate(args):
    if a == "--config-file" and i+1 < len(args):
        args[i+1] = "/config/'"$CONFIG_FILE"'"
        break
# Ensure required flags are present (guard against earlier manual patches that wiped them)
required = {
    "--endpoint-selector": "llm-d.ai/guide='"$RELEASE"'",
    "--endpoint-target-ports": "8000",
    "--zap-encoder": "json",
    "--grpc-health-port": "9003",
}
for flag, default in required.items():
    if flag not in args:
        args.extend([flag, default])
print(json.dumps(args))
' "$ARGS")
# Patch image and args in one shot
oc patch deploy "$DEPLOY" -n "$NS" --type=strategic -p "{
  \"spec\":{\"template\":{\"spec\":{\"containers\":[{
    \"name\":\"epp\",
    \"image\":\"$REGISTRY/$IMAGE_STREAM:$IMAGE_TAG\",
    \"args\":$NEW_ARGS
  }]}}}
}"
oc rollout status "deploy/$DEPLOY" -n "$NS" --timeout=5m || die "EPP did not start."

# ========================================================================
# Step 4: Update dashboard to know about the kvcompat mode
# ========================================================================
hr "Updating dashboard (adding kvcompat mode)"
D=$REPO/lab/dashboard2
oc create configmap hetero-pd-dashboard-web -n "$NS" \
  --from-file=index.html=$D/web/index.html --from-file=server.py=$D/server.py \
  --dry-run=client -o yaml | oc apply -f -
oc rollout restart deploy/hetero-pd-dashboard -n "$NS" >/dev/null 2>&1
oc rollout status deploy/hetero-pd-dashboard -n "$NS" --timeout=3m 2>/dev/null || echo "  (dashboard restart timed out, non-fatal)"
sleep 5
echo "  Dashboard: https://$(oc get route hetero-pd-dashboard -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null)"

# ========================================================================
# Step 5: Verify
# ========================================================================
hr "Verifying"
echo "  image: $(oc get deploy "$DEPLOY" -n "$NS" -o jsonpath='{.spec.template.spec.containers[?(@.name=="epp")].image}')"
CFG=$(oc get deploy "$DEPLOY" -n "$NS" -o jsonpath='{.spec.template.spec.containers[?(@.name=="epp")].args}' | grep -o 'config-file","[^"]*' | sed 's/","/: /')
echo "  $CFG"
sleep 5
POD=$(oc get pods -n "$NS" -l "llm-d-router-standalone=${DEPLOY}" --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -n "$POD" ]; then
  echo "  pod: $POD"
  oc logs "$POD" -n "$NS" -c epp --tail=30 2>/dev/null | grep -i 'kv-compat\|reject\|config\|parsed\|registered' | head -8
fi
echo
echo "kvcompat EPP deployed: kv-compat-pd-decider with rejectOnIncompatible: true"
echo
echo "To switch back to the hetero-pd-decider image:"
echo "  oc patch deploy $DEPLOY -n $NS --type=strategic -p '{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"epp\",\"image\":\"$REGISTRY/$IMAGE_STREAM:hetero-pd-dev\"}]}}}}'"
echo "  # then use the dashboard to pick a config"
