/*
Copyright 2026 The llm-d Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package hetero

import (
	"testing"
)

// TestDecideStrictDecodeOnlyNoCompatiblePrefill demonstrates what the full
// hetero-pd-decider returns when a strict decode-only endpoint has no
// compatible prefill pod. This is the scenario elevran raised in Point 3 of
// the PR #4036 review.
//
// In PR #4036 (kv-compat-filter), the deciderPlugin interface returns only
// bool, so all the filter can do is log a warning and return false.
//
// Here the full plugin returns a Decision struct with:
//   - Remote: false (do not split)
//   - Reason: "no-compatible-prefill" (a structured, metric-ready label)
//   - The reason flows into LlmdHeteroPDDecisionCount as a Prometheus label
//   - A DEBUG-level log prints the full decision with estimates
//
// This test covers all three strategies to show the reason is consistent.
func TestDecideStrictDecodeOnlyNoCompatiblePrefill(t *testing.T) {
	// Set up: T4 decode (key "kv-t4") and A10G prefill (key "kv-a10g").
	// Different keys, no approved pair → incompatible.
	t4Decode := Pod{
		Name:      "decode-t4",
		Class:     "nvidia-t4",
		CompatKey: "kv-t4-triton-attn",
		Running:   10,
	}
	a10gPrefill := Pod{
		Name:      "prefill-a10g",
		Class:     "nvidia-a10g",
		CompatKey: "kv-a10g-flash-attn",
	}

	for _, strategy := range []string{StrategyAuto, StrategyModel, StrategyGuardedStock} {
		t.Run(strategy, func(t *testing.T) {
			c := DefaultConfig()
			c.Strategy = strategy
			c.Compatibility = CompatibilityAuto
			c.Profiles = map[string]Profile{
				"nvidia-t4":   {PrefillTokensPerSec: 2000},
				"nvidia-a10g": {PrefillTokensPerSec: 8000},
			}

			d := Decide(c, promptLong, t4Decode, []Pod{a10gPrefill})

			// The decision must decline remote prefill.
			if d.Remote {
				t.Fatalf("expected Remote=false, got %+v", d)
			}

			// The reason must be "no-compatible-prefill", not a generic false.
			// This reason becomes a Prometheus label on LlmdHeteroPDDecisionCount,
			// so operators can alert on it, dashboard it, and distinguish it from
			// "no-prefill-candidate" (no pods at all) or "short-prompt" (too few tokens).
			if d.Reason != ReasonNoCompatiblePrefill {
				t.Fatalf("expected Reason=%q, got %q (full: %+v)",
					ReasonNoCompatiblePrefill, d.Reason, d)
			}

			// Prefill field is empty: no pod was selected.
			if d.Prefill != "" {
				t.Fatalf("expected empty Prefill, got %q", d.Prefill)
			}
		})
	}
}

// TestDecideStrictDecodeVsPrefillDecode contrasts two cases:
//   - A strict decode-only pod (role=decode) with no compatible prefill → no-compatible-prefill
//   - A prefill-decode pod that IS its own compatible prefill → splits normally
//
// This is the exact distinction PR #4036 addresses with a warning log;
// the full plugin handles it with structured reasons and metrics.
func TestDecideStrictDecodeVsPrefillDecode(t *testing.T) {
	c := DefaultConfig()
	c.Strategy = StrategyAuto
	c.Compatibility = CompatibilityAuto
	c.Profiles = map[string]Profile{
		"nvidia-t4":   {PrefillTokensPerSec: 2000},
		"nvidia-a10g": {PrefillTokensPerSec: 8000},
		"nvidia-l4":   {PrefillTokensPerSec: 5000},
	}

	incompatiblePrefill := Pod{
		Name:      "prefill-t4",
		Class:     "nvidia-t4",
		CompatKey: "kv-t4-triton-attn",
	}

	t.Run("strict decode-only with incompatible prefill", func(t *testing.T) {
		// L4 as decode-only, T4 as prefill with a different key.
		decodeOnly := Pod{
			Name:      "decode-l4",
			Class:     "nvidia-l4",
			CompatKey: "kv-l4-flash-attn",
			Running:   10,
		}
		d := Decide(c, promptLong, decodeOnly, []Pod{incompatiblePrefill})

		if d.Remote {
			t.Fatalf("strict decode-only with no compatible prefill must not split: %+v", d)
		}
		if d.Reason != ReasonNoCompatiblePrefill {
			t.Fatalf("reason must be %q, got %q", ReasonNoCompatiblePrefill, d.Reason)
		}
	})

	t.Run("prefill-decode pod is its own compatible prefill", func(t *testing.T) {
		// A10G as prefill-decode: it's in the prefill pool AND is the decode target.
		// Since it has the same key as itself, Eligible returns false (p.Name == decode.Name),
		// so it needs another compatible pod to split to. Give it one.
		a10g := Pod{
			Name:      "a10g-pd",
			Class:     "nvidia-a10g",
			CompatKey: "kv-a10g-flash-attn",
			Running:   10,
		}
		compatiblePeer := Pod{
			Name:      "a10g-peer",
			Class:     "nvidia-a10g",
			CompatKey: "kv-a10g-flash-attn",
		}
		d := Decide(c, promptLong, a10g, []Pod{compatiblePeer})

		// With a compatible peer, it splits.
		if !d.Remote {
			t.Fatalf("prefill-decode with a compatible peer should split: %+v", d)
		}
		if d.Prefill != "a10g-peer" {
			t.Fatalf("prefill should be a10g-peer, got %q", d.Prefill)
		}
	})

	t.Run("approved pair overrides key mismatch", func(t *testing.T) {
		// After validation, an operator approves the T4→L4 pair.
		// Now the same decode-only L4 CAN split to the T4.
		decodeOnly := Pod{
			Name:      "decode-l4",
			Class:     "nvidia-l4",
			CompatKey: "kv-l4-flash-attn",
			Running:   10,
		}
		approved := c
		approved.ApprovedPairs = []string{"kv-t4-triton-attn->kv-l4-flash-attn"}
		d := Decide(approved, promptLong, decodeOnly, []Pod{incompatiblePrefill})

		if !d.Remote {
			t.Fatalf("an approved pair should allow splitting: %+v", d)
		}
		if d.Prefill != "prefill-t4" {
			t.Fatalf("prefill should be prefill-t4, got %q", d.Prefill)
		}
	})
}
