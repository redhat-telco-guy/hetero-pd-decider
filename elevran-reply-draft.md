# Draft replies to elevran's Nov 24, 2026 comments on PR #4036

> These are replies to elevran's SECOND round of review (Nov 24), responding to our earlier answers.
> The main PR comment has Points 3 and 5 needing action, plus a Point 1 correction.
> There are also 3 inline code comments.

---

## Main PR comment reply

> Post this as a reply to elevran's Nov 24 comment that starts with "Thanks for the detailed reply. Points 1, 2 and 4 hold up."

---

Thanks for the clear feedback. Addressing each point:

**Point 3 (strict decode-only):** Agreed — the follow-up PRs don't fix this path. I went with your option (b): added a `rejectOnIncompatible` parameter to `kv-compat-pd-decider` in this PR.

When `rejectOnIncompatible: true`, the decider forces disaggregation instead of falling back silently. The prefill profile then finds zero compatible candidates (the kv-compat-filter removes them all), and `ProcessResults` returns an explicit `ServiceUnavailable` error.

Config:

```yaml
deciderPlugin:
  name: kv-compat-pd-decider
  parameters:
    innerDecider:
      name: prefix-based-pd-decider
    rejectOnIncompatible: true
```

I tested this on the AWS cluster by scaling down the compatible prefill (A10G), leaving only the incompatible T4. The EPP logs show the full flow:

```
kv-compat-pd-decider: no compatible prefill, forcing disaggregation
  so the prefill profile fails explicitly          (kv_compat.go:256)

kv-compat-filter/kv-compat-filter: Filter eliminated all endpoints
  (endpointsBefore: 2, endpoints: [])

failed to run scheduler profile, profile: prefill
  error: ServiceUnavailable - no endpoints available

Failed to process request
  error: ServiceUnavailable - no endpoints available
```

The client gets HTTP 503 immediately instead of a silent "no tokens received" timeout. 953 requests tested, all returned 503 as expected.

Default is `false` (decode-only fallback), so existing deployments are unaffected.

Unit tests added: `TestKVCompatPDDeciderRejectOnIncompatible` with subtests for compatible-prefill-available, no-compatible-with-reject-true, and no-compatible-with-reject-false, plus a factory test for config parsing.

**Point 5 (endpoint attribute):** Deferring for now. The compatibility key is consumed only by the kv-compat plugins, and the filter reads it from `endpoint.GetMetadata().Labels`, which is the same path label-producer publishes through. Making it a first-class endpoint attribute would be the right move if other components need to consume it; right now none do. Happy to add it in a follow-up once we have a second consumer or a convention for attribute registration that fits.

The filter type-asserts to `*KVCompatPDDecider` because it needs the decider's key index (the map of which prefill pods have which key). They always deploy as a pair, so the coupling is intentional. If we later make the key a proper endpoint attribute, the filter can read it from the attribute store instead of reaching into the decider, and the coupling goes away.

**Point 1 (labeler path):** Will update the README to name the compat labeler in #4037/#4038 as the expected source of the label.

---

## Inline code comment replies

> Post each of these by clicking "Reply" on the corresponding code comment thread on GitHub.

### Code comment 1: `prefillCapableRoles` re-declares the role set

> elevran wrote: "prefillCapableRoles re-declares the prefill role set that bylabel.NewPrefillRole() already owns (the same four roles). Adding a prefill-capable role in bylabel would silently stop counting it here. Export the set or a helper from bylabel and use it."

**Reply:**

Fixed — `prefillCapableRoles` now calls `bylabel.PrefillCapableRoles()` instead of declaring the roles inline. The function is already exported from `bylabel` for exactly this purpose.

### Code comment 2: `hasCompatiblePrefill` scope mismatch

> elevran wrote: "hasCompatiblePrefill counts every prefill-capable endpoint in the notification scope, not the candidates that survive the prefill profile's filters. A request can pass the decider, have every candidate removed, and then hit the hard error in ProcessResults instead of the decode-only fallback this plugin exists to provide. Either scope the count to the endpoints the prefill profile will consider, or state the limitation in the README."

**Reply:**

Acknowledged. The decider runs before the prefill profile, so it cannot know what other filters will remove. Scoping the count to post-filter candidates would require the decider to simulate the entire prefill profile pipeline, which breaks the plugin boundary.

The `rejectOnIncompatible` parameter addresses the most critical case: when no KV-compatible prefill exists at all, the request fails explicitly instead of falling silently into `ProcessResults`. For the gap where a compatible prefill exists in the index but is removed by another filter — that is a general scheduling limitation (any decider can be overridden by a later filter), and I will add a note in the README stating this assumption.

### Code comment 3: README should name the labeler

> elevran wrote: "This PR ships without the labeler, so this sentence leaves the reader asking where the key comes from. Name the path that sets the label (the labeler in #4037/#4038) next to 'whatever deploys or labels the model servers'."

**Reply:**

Will update. The sentence will read something like: "Each endpoint carries a compatibility key in a label (`llm-d.ai/kv-compat-key` by default), set by the compat labeler shipped in #4037/#4038 or by any deployment tool that patches the label."

---

## How to post the inline code comment replies

On the PR page (https://github.com/llm-d/llm-d-router/pull/4036), scroll down to each inline code comment. Each one has a text box with "Reply..." — click it, paste the reply, and click "Add single comment" (or "Start a review" if you want to batch them).
