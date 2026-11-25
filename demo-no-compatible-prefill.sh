#!/usr/bin/env bash
# Demonstrate how hetero-pd-decider handles the strict decode-only scenario
# elevran raised in PR #4036 Point 3.
#
# What it does:
#   1. Pauses the compat labeler (so labels stay put)
#   2. Saves the L4 decode pod's current kv-compat-key
#   3. Relabels the L4 decode pod with a FAKE key that no prefill matches
#   4. Sends a few long-doc requests via the dashboard (idle-long, 1 min)
#   5. Captures EPP logs showing Decision{Remote:false, Reason:"no-compatible-prefill"}
#   6. Captures Prometheus metrics showing llm_d_epp_hetero_pd_decision_total
#   7. Restores the original key and re-enables the labeler
#
# Run from your Mac:  bash demo-no-compatible-prefill.sh
#
# Prerequisites: oc login, namespace hetero-pd-aws, dashboard and EPP running.

set -euo pipefail

NS="${NS:-hetero-pd-aws}"
DASHBOARD="https://hetero-pd-dashboard-hetero-pd-aws.apps.ocp.qq9hf.sandbox871.opentlc.com"
COMPAT_LABEL="llm-d.ai/kv-compat-key"
FAKE_KEY="kv-INCOMPATIBLE-DEMO"
EVIDENCE_DIR="evidence/demo-no-compatible-prefill-$(date +%Y%m%d-%H%M%S)"

mkdir -p "$EVIDENCE_DIR"
echo "Evidence will be saved in: $EVIDENCE_DIR"
echo ""

# ──────────────────────────────────────────────────────
# Step 0: Discover pods and current state
# ──────────────────────────────────────────────────────
echo "=== Step 0: Discover pods ==="

DECODE_POD=$(oc get pods -n "$NS" -l llm-d.ai/role=decode -o jsonpath='{.items[0].metadata.name}')
EPP_POD=$(oc get pods -n "$NS" -l app.kubernetes.io/component=endpoint-picker -o jsonpath='{.items[0].metadata.name}')
# fallback: try app=llm-d-epp label
if [[ -z "$EPP_POD" ]]; then
  EPP_POD=$(oc get pods -n "$NS" -l app=llm-d-epp -o jsonpath='{.items[0].metadata.name}')
fi
# fallback: grep for epp in pod names
if [[ -z "$EPP_POD" ]]; then
  EPP_POD=$(oc get pods -n "$NS" --no-headers | grep -i epp | head -1 | awk '{print $1}')
fi

ORIGINAL_KEY=$(oc get pod "$DECODE_POD" -n "$NS" -o jsonpath="{.metadata.labels['llm-d\.ai/kv-compat-key']}")

echo "  Decode pod:    $DECODE_POD"
echo "  EPP pod:       $EPP_POD"
echo "  Original key:  $ORIGINAL_KEY"
echo ""

# Save state for restore
echo "$ORIGINAL_KEY" > "$EVIDENCE_DIR/original-key.txt"
echo "$DECODE_POD" > "$EVIDENCE_DIR/decode-pod.txt"

# ──────────────────────────────────────────────────────
# Step 1: Pause the compat labeler
# ──────────────────────────────────────────────────────
echo "=== Step 1: Pause compat labeler ==="
oc scale deployment/kv-compat-labeler -n "$NS" --replicas=0
echo "  Labeler scaled to 0 (labels won't be overwritten)"
sleep 3

# ──────────────────────────────────────────────────────
# Step 2: Snapshot metrics BEFORE the test
# ──────────────────────────────────────────────────────
echo ""
echo "=== Step 2: Snapshot metrics BEFORE ==="

# Get the EPP metrics port
EPP_IP=$(oc get pod "$EPP_POD" -n "$NS" -o jsonpath='{.status.podIP}')
# Try common metrics ports: 9090, 8080, 8888, 2112
METRICS_URL=""
for PORT in 9090 9091 8080 8888 2112; do
  RESULT=$(oc exec "$EPP_POD" -n "$NS" -- curl -s "http://localhost:${PORT}/metrics" 2>/dev/null | head -1 || true)
  if [[ "$RESULT" == "# "* ]]; then
    METRICS_URL="http://localhost:${PORT}/metrics"
    echo "  Metrics available at port $PORT"
    break
  fi
done

if [[ -n "$METRICS_URL" ]]; then
  oc exec "$EPP_POD" -n "$NS" -- curl -s "$METRICS_URL" 2>/dev/null \
    | grep -E "hetero_pd_decision_total|hetero_pd_pair_exclusions" \
    > "$EVIDENCE_DIR/metrics-before.txt" 2>/dev/null || echo "  (no hetero_pd metrics yet — expected on first run)"
  echo "  Saved metrics-before.txt"
  cat "$EVIDENCE_DIR/metrics-before.txt" 2>/dev/null || true
else
  echo "  WARNING: could not find metrics endpoint. Will try port-forward later."
fi

# ──────────────────────────────────────────────────────
# Step 3: Relabel L4 decode pod with INCOMPATIBLE key
# ──────────────────────────────────────────────────────
echo ""
echo "=== Step 3: Relabel decode pod with FAKE incompatible key ==="
echo "  $DECODE_POD: $ORIGINAL_KEY → $FAKE_KEY"
oc label pod "$DECODE_POD" -n "$NS" "$COMPAT_LABEL=$FAKE_KEY" --overwrite
echo "  Done. Now NO prefill pod matches the decode pod's key."
echo ""

# Verify
echo "  Current labels:"
oc get pods -n "$NS" -l llm-d.ai/role -o custom-columns='NAME:.metadata.name,ROLE:.metadata.labels.llm-d\.ai/role,KEY:.metadata.labels.llm-d\.ai/kv-compat-key' \
  | tee "$EVIDENCE_DIR/labels-during.txt"
echo ""

# Wait a moment for the EPP to pick up the label change via endpoint events
echo "  Waiting 10s for EPP to pick up the label change..."
sleep 10

# ──────────────────────────────────────────────────────
# Step 4: Run a short test to trigger decisions
# ──────────────────────────────────────────────────────
echo ""
echo "=== Step 4: Run idle-long scenario (1 min, docs only) ==="
echo "  Every doc request goes to the L4 decode pod."
echo "  The plugin sees no compatible prefill → Reason: no-compatible-prefill"
echo ""

# Use the dashboard API to start an idle-long run
curl -s -X POST "$DASHBOARD/api/traffic" \
  -H "Content-Type: application/json" \
  -d '{
    "mode": "auto",
    "scenario": "idle-long",
    "minutes": 1,
    "users": 0,
    "docsPerSec": 0.5,
    "chatTokens": 250,
    "docTokens": 2000
  }' | python3 -m json.tool 2>/dev/null || echo "(traffic started)"

echo ""
echo "  Test running for 60 seconds..."
echo "  (The decode pod will handle requests locally — no KV split.)"
sleep 65

# Check result
echo ""
echo "  Test results:"
curl -s "$DASHBOARD/api/state" | python3 -c "
import sys, json
d = json.load(sys.stdin)
t = d.get('trafficTotal', d.get('traffic', {}))
print(f'  Mode:     {t.get(\"mode\",\"?\")}')
print(f'  Scenario: {t.get(\"scenario\",\"?\")}')
print(f'  Docs:     {t.get(\"docDone\",0)}')
print(f'  Errors:   {t.get(\"errors\",0)}')
print(f'  Moved:    {t.get(\"moved\",0)} (should be 0 — no split)')
print(f'  Kept:     {t.get(\"kept\",0)} (all local)')
" 2>/dev/null | tee "$EVIDENCE_DIR/test-result.txt"

# ──────────────────────────────────────────────────────
# Step 5: Capture EPP logs showing the Decision
# ──────────────────────────────────────────────────────
echo ""
echo "=== Step 5: Capture EPP logs ==="

# Get logs from the last 2 minutes, filter for the decision log line
oc logs "$EPP_POD" -n "$NS" --since=2m 2>/dev/null \
  | grep -E "no-compatible-prefill|hetero-pd-decider decision|no prefill endpoint" \
  | head -30 \
  | tee "$EVIDENCE_DIR/epp-logs-filtered.txt"

echo ""
echo "  Full decision logs (last 2 min):"
oc logs "$EPP_POD" -n "$NS" --since=2m 2>/dev/null \
  | grep "hetero-pd-decider" \
  | head -50 \
  | tee "$EVIDENCE_DIR/epp-logs-hetero.txt"

# ──────────────────────────────────────────────────────
# Step 6: Snapshot metrics AFTER the test
# ──────────────────────────────────────────────────────
echo ""
echo "=== Step 6: Snapshot metrics AFTER ==="

if [[ -n "$METRICS_URL" ]]; then
  oc exec "$EPP_POD" -n "$NS" -- curl -s "$METRICS_URL" 2>/dev/null \
    | grep -E "hetero_pd_decision_total|hetero_pd_pair_exclusions" \
    | tee "$EVIDENCE_DIR/metrics-after.txt"
  echo ""
  echo "  Look for: reason=\"no-compatible-prefill\",remote_prefill=\"false\""
else
  echo "  Trying port-forward to get metrics..."
  oc port-forward "$EPP_POD" -n "$NS" 19090:9090 &
  PF_PID=$!
  sleep 2
  curl -s "http://localhost:19090/metrics" 2>/dev/null \
    | grep -E "hetero_pd_decision_total|hetero_pd_pair_exclusions" \
    | tee "$EVIDENCE_DIR/metrics-after.txt" || true
  kill $PF_PID 2>/dev/null || true
fi

# ──────────────────────────────────────────────────────
# Step 7: RESTORE — put the original key back, restart labeler
# ──────────────────────────────────────────────────────
echo ""
echo "=== Step 7: Restore original state ==="

echo "  Restoring key: $FAKE_KEY → $ORIGINAL_KEY"
oc label pod "$DECODE_POD" -n "$NS" "$COMPAT_LABEL=$ORIGINAL_KEY" --overwrite

echo "  Scaling labeler back to 1..."
oc scale deployment/kv-compat-labeler -n "$NS" --replicas=1

echo "  Verifying labels restored:"
oc get pods -n "$NS" -l llm-d.ai/role -o custom-columns='NAME:.metadata.name,ROLE:.metadata.labels.llm-d\.ai/role,KEY:.metadata.labels.llm-d\.ai/kv-compat-key' \
  | tee "$EVIDENCE_DIR/labels-after.txt"

# ──────────────────────────────────────────────────────
# Summary
# ──────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════"
echo "  DEMO COMPLETE"
echo "════════════════════════════════════════════════════"
echo ""
echo "Evidence saved in: $EVIDENCE_DIR/"
echo ""
echo "Files:"
ls -1 "$EVIDENCE_DIR/"
echo ""
echo "What to show elevran:"
echo "  1. labels-during.txt    — decode pod has INCOMPATIBLE key, no prefill matches"
echo "  2. epp-logs-filtered.txt — Decision with reason=no-compatible-prefill"
echo "  3. metrics-after.txt    — Prometheus counter with reason label"
echo "  4. test-result.txt      — moved=0 (no split happened), all requests kept local"
echo ""
echo "Key takeaway: PR #4036 can only return bool and log a warning."
echo "The full plugin returns a structured Decision with Reason, records it"
echo "as a Prometheus metric, and operators can alert/dashboard on it."
