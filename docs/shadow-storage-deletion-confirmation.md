# Shadow Storage: confirming a remote deletion

This is an implementation plan, not a feature currently provided by Softgram.

`deleteMessagesInteractively` and `removePeerChat` finish after a local Postbox transaction. They enqueue a cloud
operation and remove local state before the server replies. Their completion signals must not be used as remote
confirmation. `ManagedCloudChatRemoveMessagesOperations` also turns several RPC errors into completed signals; removing
an operation-log entry therefore does not prove that the server accepted the request. Both the legacy executor and the
Lean outbox use that request code.

For a future opt-in Shadow deletion, persist a unique operation identifier in the actual queued operation and a
corresponding pending record in the same transaction. The pending record must reference the durable archive and its
precise peer, message IDs and intended remote action. Never match an answer to a record by message ID alone: an older
queued request may concern the same message. Existing operations need backward-compatible decoding and unchanged
behaviour when the identifier is absent.

The executor must record answers from the request itself, before errors are discarded. For batched message deletion,
record the outcome of each batch separately: one successful batch does not confirm the rest. A confirmed state requires
an actual successful Telegram response to every required request; a definite refusal is a failure, a transient error or
lost response remains pending, and a missing input peer is not success. Persist the result atomically before an outbox
entry can be removed. Retried requests must be idempotently associated with the same operation. The user-facing view
must be driven by this persisted state, not by signal completion.

History deletion may return a nonzero offset and require multiple requests. Confirm it only after the terminal successful
response with zero offset. Group/channel deletion and leave have different RPCs and permissions; do not treat successful
leave as deletion for everyone. Secret-chat deletion is a separate encrypted protocol and needs its own acknowledgement
semantics; do not label it confirmed based on the cloud executor.

Tests should cover actual response versus an error, a transient failure and retry, an absent peer, partial failure across
multiple batches, multi-page history deletion, restart between response and commit, and two requests involving the same
message. Exercise both old and Lean executors. No destructive request should be submitted by the future UI until the
complete local archive, including required media, has been durably saved and space checks have succeeded.

## Selected-message preparation checkpoint (2026-12-06)

The disabled selected-message prototype already has operation IDs, persistent per-batch progress,
status/operation matching and shared old/Lean execution. This does not make it safe to enable:
`_internal_enqueueShadowDeletion` accepts text with `message.media.isEmpty`, but that can still
carry inline/custom-emoji or embedded rich media. It also overwrites an existing archive row.
The ordinary archive's asynchronous best-effort capture is not authorization for a remote deletion.

Finish this path in order, without enabling whole-chat or secret deletion:

1. Prepare operation-owned immutable snapshots and every required supported resource. Missing,
   unsupported or mismatched content must leave the live messages untouched and enqueue no RPC.
   Reuse MediaBox shadow staging/copy primitives, but require complete lengths and an explicit
   durability barrier; the existing capture rename alone is not that barrier.
2. Define how an already saved generation is preserved or rejected on collision. Bind the pending
   operation to exact snapshot/generation identities, not just original message IDs. Pin preparation
   and committed pending copies against ordinary cleanup and eviction.
3. Immediately before enqueue, re-read versions, content, policy, permissions, overlapping operations,
   free disk space and the complete archive budget. Atomically persist archive/index, the pending
   operation and the actual operation-log entry. Cancellation before that transaction sends nothing;
   disposing the UI after commit must not cancel or discard a durable queued operation.
4. Recover interrupted prepare/publish work without guessing that unassigned files can be removed.
   Keep crash recovery and operation ownership separate from the ordinary orphan accounting.
5. Revalidate retained copies before each remote batch. Use actual successful responses for progress;
   preserve precise resume position across partial failure, transient/lost responses and restart.
   Expose persistent pending/failed/confirmed state. Enable only the selection types with verified
   retention and acknowledgement semantics; keep unsupported destructive choices disabled.

### Regression acceptance order

- **P0, before enabling UI:** exercise the real enqueue gate through a narrow Postbox/preflight
  seam (the current Account dependency is absent from StateSyncFixture). Inject free-space results.
  Verify atomic archive/status/outbox creation and no live deletion before response. Invalid,
  duplicate, cross-peer/missing, restricted/suppressed or overlapping selections, missing or
  incomplete inline/attachment media, unknown inventory and insufficient space must leave no
  partial archive/status/operation or RPC. Reuse archive availability/stage-2 media fixtures.
- **P1, both executors:** use OutboxFixesTests' ScriptedServer hold/release to assert that a held
  request keeps live messages and the archive; successful batches advance precisely, while definite
  refusal preserves the copy and marks failure. Extend existing wrong-batch/progress tests with
  skipped counts, duplicate acknowledgements and lost responses. Add operation decoding without
  the optional shadow ID. A reopen or response/commit barrier is needed to test restart between
  server success and Postbox acknowledgement, resuming the same operation ID and completed count.
- **P2, presentation:** model and visually verify pre-commit cancel, persistent pending progress,
  failed/confirmed states and unavailable retained copy. UI disposal is not remote confirmation.
  These checks need the future preserve/delete UI hook; existing local-cleanup UI is not that hook.
