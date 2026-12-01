# Private and Cloud conversations

This plan adds explicit conversation routing and protects the Studio's oMLX server from overlapping private jobs.

## Conversation choice

- Offer **Private** and **Cloud** when starting a conversation. Show the selected route in the chat header and persist it with the conversation.
- Switching routes starts a fresh conversation. Keep existing history associated with its original connection and require an explicit route for new conversations.
- Use separate Hermes profiles for Private and Cloud. Enforce Private on the Studio with Inkling through oMLX, local auxiliary inference and tools, restricted egress, and no cloud fallback. Cloud uses Codex through the eligible ChatGPT subscription.

## Direct ChatGPT subscription sign-in

- Offer **Continue with ChatGPT** in Cloud setup once Tether has a supported registration path. The documented dynamic registration flow is for open-source and locally hosted apps. Tether's public repository currently has no open-source license. Confirm eligibility for the intended distribution before enabling this flow.
- Use OpenAI's browser authorization flow with PKCE, state, nonce, and a loopback callback for dynamic registration. Validate the ID token and the plan-usage scopes, store credentials in Keychain per authorized account, and handle refresh, reauthorization, and sign-out.
- Keep direct ChatGPT and Hermes Cloud as distinct providers. Bind each Cloud conversation to its original account and provider. Send only that conversation's history to the selected provider. Private requests continue through the Studio queue.
- Stream supported requests through the Responses API. The subscription preview requires client-managed history and disables background mode. Show direct ChatGPT replies as an interactive chat and reserve durable job controls for providers that support them.
- Before rollout, verify callback delivery on a physical iPhone, eligible and ineligible accounts, expired authorization, interrupted streams, and that Cloud sends zero requests to the Inkling endpoint.

[OpenAI registration guide](https://developers.openai.com/siwc/token-sharing-open-source/sign-in) · [Responses API preview limitations](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations)

## Studio queue and overload protection

- Keep one durable Studio-side queue for Inkling. Initially admit at most **one active private job** across devices. Cloud jobs run independently. Route every participating Inkling caller through the same admission gate.
- Show **Queued**, **Running**, **Completed**, and **Failed** in Activity. Restore status after reconnecting. Use stable submission IDs so reconnects and retries cannot launch duplicate work.
- Bound the waiting queue and reject excess work with a clear message. Queue work before it reaches oMLX. Use one resident Inkling instance and prevent concurrent private inference calls, including helpers and subagents.
- Set Studio-side token budgets for the full request, including history, attachments, tool output, and reserved generation. Reject requests that exceed the budget before prefill and explain how to shorten them. Base the limits on measurements from this Studio.
- Check oMLX readiness and host memory pressure before dispatch. Set an inference memory budget that leaves headroom for macOS and other Studio workloads. Pause dispatch if the service is unhealthy, memory pressure is elevated, or swap is growing beyond the measured budget. Resume after recovery with bounded backoff. Surface the reason in Activity.
- Keep the active slot until the backend confirms that execution ended, including after cancellation, a timeout, or a worker restart. Reconcile the existing run before dispatching another. Use bounded backoff for health checks and report failures without sending private work to another provider.

## Acceptance before rollout

- Submit two private jobs from separate clients and verify one runs while the other stays queued. Submit a Cloud job at the same time and verify it can run independently.
- Verify queue saturation, duplicate submission, cancellation, client disconnect, and backend restart. Check that the app does not keep submitting work when oMLX is unavailable and that private history stays private.
- Measure end-to-end latency, time to first token, peak memory, memory pressure, and swap growth with representative Hermes tasks at one active job. Include cold starts, long histories, tool-heavy runs, and the Studio's usual background workloads. Verify oversized requests and memory-pressure conditions never reach inference. Test two concurrent jobs only after the single-job baseline is stable and shows headroom. Keep the limit at one unless two jobs improve throughput while meeting the latency and memory budget.
