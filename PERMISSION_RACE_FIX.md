# Sub-agent permission race: `PermissionNotFoundError` + hung sub-agent

## Summary

When a **sub-agent** (a child session spawned by the `task` tool) invokes tools
that require permission, the plugin would:

1. show the permission prompt as normal, but on accept surface
   `PermissionNotFoundError: Permission request not found: per_...`, and
2. leave the sub-agent **hung forever** with no way to proceed.

Parent-session permissions were unaffected. The trigger is specific to
sub-agents because they characteristically fire **multiple tool calls in
parallel**, all sharing one child `sessionID`. That interacts badly with the
OpenCode server's *same-session cascade* resolution and the plugin's
single-dialog reply queue.

This document explains the exact mechanism and why the fix is correct.

---

## Background: how permissions work across the two processes

The Neovim plugin talks to the OpenCode server (`sst/opencode`, verified against
v1.15.12) over HTTP + an SSE event stream.

Server side (`packages/opencode/src/permission/index.ts`):

- Pending permissions live in a single `Map<PermissionID, { info, deferred }>`
  inside an `InstanceState` keyed by **`project.id`**. This map is **shared by
  the parent session and every child (sub-agent) session** in the project.
- `ask()` adds an entry, publishes `permission.asked`, then **blocks the tool's
  fiber** on `Deferred.await(deferred)`. There is **no timeout** — the fiber is
  released only when `reply()` resolves the deferred (or the instance scope is
  torn down).
- `reply({ requestID, reply })`:
  - `pending.get(requestID)`; if missing → `NotFoundError`
    (HTTP `PermissionNotFoundError`).
  - `pending.delete(requestID)` **synchronously**, publish `permission.replied`.
  - `"once"` → resolve that deferred only. **No cascade.**
  - `"reject"` → fail that deferred, **then cascade**: for every *other* pending
    entry with the **same `sessionID`**, delete it, publish `permission.replied`,
    and fail its deferred.
  - `"always"` → resolve that deferred, add its `always` patterns to the
    `approved` ruleset, **then cascade**: for every other pending entry with the
    same `sessionID` whose patterns now all evaluate to `allow`, delete it,
    publish `permission.replied`, and resolve its deferred.
- The HTTP route `POST /session/:sessionID/permissions/:permissionID` only uses
  `:sessionID` to gate `requireSession` (which **succeeds** for child sessions —
  they are persisted with a `parent_id`). The actual lookup in `reply()` keys
  **only on `permissionID`**.

The key consequences:

- A reply to one permission can **delete sibling permissions of the same
  session server-side**, emitting `permission.replied` for each — with **no
  client reply** involved.
- Once a permission is deleted from the map, **any further reply to that id
  returns `PermissionNotFoundError`**.

---

## The bug

Sub-agents fire parallel tool calls, so the server holds **several pending
permissions with the same child `sessionID`** at once. The plugin, however,
tracked permissions with:

- a single dialog that only ever shows `queue[1]`,
- an array `permission_queue`,
- a separate store list `state.pending_permissions`, and
- a reply path that **deferred the reply by 50 ms** and only removed the
  permission from the queue *after* sending.

There was **no notion of "this id was already resolved"**, the `.catch` handler
did **not** dequeue on `PermissionNotFoundError`, and the cancel/abort path sent
`reject` to **all** pending permissions.

### Failure 1 — the `PermissionNotFoundError`

```mermaid
sequenceDiagram
    autonumber
    participant U as User
    participant P as Plugin (nvim)
    participant S as Server (opencode)

    Note over S: Sub-agent fires P1 (bash) and P2 (bash)<br/>in parallel, same child sessionID
    S-->>P: permission.asked (P1)
    S-->>P: permission.asked (P2)
    Note over P: queue = [P1, P2], dialog shows P1

    U->>P: Click "Allow always" on P1
    P->>S: POST .../permissions/P1 {response:"always"}
    Note over S: reply(P1): delete P1, succeed P1<br/>cascade: P2 same session & now allowed<br/>=> delete P2, succeed P2
    S-->>P: permission.replied (P1)
    S-->>P: permission.replied (P2)
    Note over P: dialog advances to P2 and/or<br/>cancel/abort loop still has P2 queued

    P->>S: POST .../permissions/P2 {response:...}
    Note over S: pending.get(P2) = nil
    S-->>P: 400 PermissionNotFoundError (P2)
    Note over P: old .catch shows red ERROR<br/>and does NOT dequeue P2
```

### Failure 2 — the hang (the load-bearing symptom)

The hang happens when a pending permission's deferred is **never resolved** while
the plugin believes it has handled everything. The array-based queue plus the
50 ms defer makes this reachable: a concurrently-arriving `permission.replied`
event removes an entry and **shifts the array** between the moment `on_select`
captured `queue[1]` and the moment the deferred reply fires, so an entry can be
dropped from the UI before it is ever answered — yet its server-side deferred is
still parked (no timeout).

```mermaid
sequenceDiagram
    autonumber
    participant U as User
    participant P as Plugin (nvim)
    participant S as Server (opencode)

    Note over S: P1, P2 pending (same child session,<br/>DIFFERENT types so no cascade between them)
    S-->>P: permission.asked (P1)
    S-->>P: permission.asked (P2)
    Note over P: queue = [P1, P2], dialog shows P1

    U->>P: Click on P1
    Note over P: on_select captures permission = queue[1] (P1)<br/>schedules reply in 50 ms (OLD behavior)

    S-->>P: permission.replied (X) arrives in the window
    Note over P: remove_permission shifts the array;<br/>an entry can be dropped from the UI

    Note over P: 50 ms later: reply for P1 sent,<br/>remove_permission runs again
    Note over P: queue now empty -> dialog closed
    Note over S: P2 never received a reply<br/>P2.deferred still awaited (no timeout)
    Note over S,P: Sub-agent fiber blocked on P2 forever => HANG
```

The cancel/abort path made this worse: it looped over **all**
`state.pending_permissions` and sent `reject` to each, but the **first** reject
cascades and deletes the rest server-side, so every subsequent iteration hit
`PermissionNotFoundError`.

---

## The fix

The root problem is that the plugin had no single source of truth for
"this permission id has been resolved," and it conflated **UI removal** with
**resolution**. The fix introduces an explicit resolved-id set and routes every
reply path through it.

Files changed:

- `lua/opencode/ui/permission_window.lua`
- `lua/opencode/commands/handlers/permission.lua`
- `lua/opencode/ui/renderer/events.lua`
- `lua/opencode/services/session_runtime.lua`

### 1. A resolved-id set as the single source of truth

`permission_window.lua` gains `mark_resolved` / `unmark_resolved` /
`is_resolved` backed by `M._resolved_ids`, cleared in `clear_all` (which runs on
session reset / server reconnect). Permission ids are per-`ask` unique
(`per_...`), so clearing between sessions cannot drop a still-needed id.

`add_permission` skips ids already resolved, so a permission the server already
cascade-resolved cannot be re-queued or re-shown.

### 2. Decouple UI removal from resolution

`remove_permission` no longer marks an id resolved — it is purely a UI-queue
operation. Resolution is now asserted **only** where a reply actually happens or
where the server tells us it happened. This is what keeps a *still-pending*
sibling answerable (see the correctness argument below).

### 3. Dequeue before the deferred reply

`on_select` now calls `remove_permission(id)` **before** the 50 ms deferred
reply, so a concurrently-arriving `permission.replied` event cannot shift the
array and repoint the captured reply at a different permission.

### 4. Guard the reply site and treat the 404 as benign

`respond_to_permission`:

- returns early if `is_resolved(id)`;
- otherwise `mark_resolved(id)` then sends;
- in `.catch`, a `PermissionNotFoundError` is treated as an expected race —
  remove the id from the queue quietly (no red error);
- any **other** (transient/transport) failure **re-queues** the permission
  (`unmark_resolved(id)` then `add_permission(...)`) and shows the error.
  Re-queueing — not merely unmarking — is required because `on_select` already
  dequeued the permission up front (step 3); without re-inserting it, the reply
  never landed yet the permission is gone from the UI, orphaning the
  still-pending server request and hanging the tool fiber.

### 5. Mark resolved on server cascade events

`on_permission_replied` marks the replied id resolved before removing it, so the
server's cascade `permission.replied` events block any later reply to those
siblings.

### 6. Guard the cancel/abort loop

The cancel loop checks `is_resolved` and marks resolved before each `reject`, so
aborting no longer fires `reject` at permissions the first reject already
cascade-resolved.

### Resulting flow

```mermaid
sequenceDiagram
    autonumber
    participant U as User
    participant P as Plugin (nvim)
    participant S as Server (opencode)

    S-->>P: permission.asked (P1)
    S-->>P: permission.asked (P2)
    Note over P: queue = [P1, P2]

    U->>P: Click "Allow always" on P1
    Note over P: remove P1 from queue (UI only)
    P->>P: mark_resolved(P1)
    P->>S: POST .../permissions/P1 {response:"always"}
    Note over S: reply(P1): succeed P1; cascade resolves<br/>any same-session siblings it covers

    S-->>P: permission.replied (P1)
    P->>P: mark_resolved(P1) + remove (no-op)
    S-->>P: permission.replied (P2) (only if cascade covered P2)
    P->>P: mark_resolved(P2) + remove P2

    alt P2 was covered by the cascade
        Note over P: P2 already resolved -> never re-sent. No 404.
    else P2 is a different type, still pending
        Note over P: P2 stays queued & answerable.<br/>User answers P2 normally -> single reply, no 404.
    end
    Note over S,P: Every pending deferred is resolved exactly once. No hang.
```

---

## Why this is correct (and minimal)

- **No double reply.** Every reply path (`on_select` → deferred reply, the
  cancel loop, and direct command actions) goes through `is_resolved` /
  `mark_resolved`. Once an id is replied-to — by us or by a server cascade
  (`permission.replied`) — no further reply is sent for it, so the server's
  "already deleted" case is never hit.

- **No hang.** Because UI removal is decoupled from resolution and the queue is
  no longer mutated underneath an in-flight deferred, no pending permission is
  dropped from the UI without either being replied-to by the user or resolved by
  a server `permission.replied` event. A reply that *fails* (other than the
  benign 404) **re-queues** the permission, so it is never silently lost while
  its server request is still pending. Every server-side deferred is therefore
  resolved exactly once, so no tool fiber stays blocked.

- **Still-pending siblings remain answerable.** The `"always"` cascade only
  resolves siblings whose patterns it actually covers; a different permission
  type (e.g. `P1=bash`, `P2=edit`) is **not** cascade-resolved. Because
  `mark_resolved` is only ever applied to ids the server actually replied to (or
  that we are actively replying to), such a `P2` is left untouched, stays in the
  queue, and can be answered normally.

- **Benign error stays benign, real errors stay visible.** Only
  `PermissionNotFoundError` is swallowed (it is an expected consequence of the
  server cascade) and its permission is dequeued. Any other failure re-queues
  the permission and notifies, so it remains both visible and answerable.

- **No leak.** `_resolved_ids` is cleared in `clear_all`, which runs on session
  reset and server reconnect. Permission ids are unique per ask, so a cleared id
  is never needed again.

### Residual edge (benign)

If two same-session permissions are replied to in rapid succession and the
`"always"`/`"reject"` cascade for the first lands *between* the second reply
being sent and its response arriving, the second reply can still hit the server
after its entry was cascade-deleted. The server returns `PermissionNotFoundError`
on the wire — but this fix makes it **benign and non-user-visible**: the
`.catch` swallows it and dequeues the id. No hang results, because the server
already resolved that permission's deferred during the cascade.

### Optional upstream complement

Making the server's `reply()` **idempotent** (return success instead of
`NotFoundError` when the entry is already gone) would remove the error class
entirely, including the residual on-the-wire 404 above. It is **not** required:
the hang is a client-side queue-desync problem and is fully fixed here in the
plugin regardless.

---

# Sub-agent permission drop: the prompt that never appears (second bug)

## Summary

The fix above made an already-displayed sub-agent permission safe to answer.
But a **different** sub-agent hang remained: a permission prompt that the user
**never sees at all**. The tool fiber blocks forever because the
`permission.asked` event is **filtered out before any UI code runs**, so no
dialog is ever created and no reply is ever possible.

This is not a queue-desync (the first bug); it is an **event-scope drop caused
by an ordering race** between the sub-agent's permission event and the parent
session's `task` tool part. The two bugs are independent and stack:

- **Bug 1 (above):** prompt shown → answered → `PermissionNotFoundError` / hang.
- **Bug 2 (here):** prompt **never shown** → no answer possible → hang.

---

## Background: the per-event session-scope filter

Every server event the plugin renders passes through a scope gate before its
handler runs. `lua/opencode/ui/renderer.lua` subscribes each handler through
`event_scope.scoped_callback`, which wraps it so the handler only fires when
`event_scope.should_handle(event_name, properties)` returns `true`
(`lua/opencode/ui/event_scope.lua`). The permission policy is
`session_scope.belongs_to_active_session`.

`session_scope.belongs_to_session(request, session_id)`
(`lua/opencode/ui/session_scope.lua`) returns `true` for a permission **only**
when one of these holds:

1. `request.sessionID == active_session.id` — false for a **child** session
   while the user is viewing the **parent**.
2. `render_state:get_task_part_by_child_session(request.sessionID) ~= nil` — the
   **child ↔ task-part link** exists.
3. the request's `tool.messageID` is found in `state.messages` — child-session
   messages are **not** in `state.messages` (they live in
   `render_state._child_session_parts`), so this is false.
4. the request has **no** `sessionID` at all (legacy interactive ask).

For a sub-agent permission, everything therefore hinges on condition **#2**: the
child↔task-part link.

### Where that link comes from (and why it is late)

The link `_child_session_task_parts[childSessionID] = taskPartID` is established
**only** by `RenderState:_index_task_part_child_session`
(`lua/opencode/ui/render_state.lua`), which reads the child id from the
**parent's `task` tool part**:

```lua
-- render_state.lua
if not part or part.tool ~= 'task' then return nil end
local metadata = part.state and part.state.metadata
return metadata and metadata.sessionId or nil
```

That function runs only from `set_part` / `update_part_data`, i.e. **when the
parent's `task` part is rendered with `state.metadata.sessionId` already
populated.**

So the link exists only *after* the parent task part carrying
`metadata.sessionId` has been processed.

---

## The bug

A sub-agent fires `permission.asked` **as soon as it calls a tool**. The
server can deliver that event **before** the parent's `task` part update that
carries `metadata.sessionId`. At filter time, none of conditions #1–#4 hold:

- #1: parent is active, not the child.
- #2: `get_task_part_by_child_session(childSessionID)` is still `nil` — the link
  is not indexed yet.
- #3/#4: child messages are not in `state.messages`, and the event *does* carry a
  `sessionID`.

→ `should_handle` returns `false` → the wrapped handler never runs →
`on_permission_updated` → `add_permission` is **never called**. The event is
**dropped and never retried**. The server-side deferred is never resolved (there
is no server timeout), so the sub-agent tool fiber **hangs forever** — with no
prompt ever visible to the user.

```mermaid
sequenceDiagram
    autonumber
    participant S as Server (opencode)
    participant ES as event_scope.should_handle
    participant SS as session_scope
    participant RS as render_state
    participant UI as permission UI

    Note over S: Sub-agent (child sessionID) calls a tool
    S-->>ES: permission.asked (sessionID = child)
    ES->>SS: belongs_to_active_session(permission)
    SS->>RS: get_task_part_by_child_session(child)
    RS-->>SS: nil  (parent task part not indexed yet)
    SS-->>ES: false
    Note over ES,UI: handler skipped → add_permission never called
    Note over UI: no dialog, no prompt
    S-->>ES: message.part.updated (parent task part, metadata.sessionId)
    ES->>RS: set_part → _index_task_part_child_session(child)
    Note over RS: link now exists — but too late;<br/>the permission.asked was already dropped
    Note over S,UI: child deferred still awaited (no timeout) ⇒ HANG
```

### Why the existing safety nets miss it

- The `message.part.updated` policy (`active_part`) already has a fallback that
  lets **unlinked child tool parts** through (`part.sessionID ~= '' and
  (part.tool ~= nil or part.type == 'tool')`). Permission events were **never
  given the analogous treatment**, so child tool *output* can render while the
  child *permission* is silently dropped.
- `restore_pending_permissions` (`permission_window.lua`) re-queries the server's
  `/permission` list and re-injects pending permissions — but it runs **only on
  session switch / reconnect**, and it filters again through
  `belongs_to_session`. While the user stays on the parent session it never runs,
  so a dropped permission is never recovered.

### Why it left no log trail

The debug log only recorded **outgoing** replies. A permission that was filtered
out *inbound* produced **no log line at all**, which is exactly why the failure
was invisible: nothing proved the event had even arrived.

---

## The fix

The naive fix — loosen the permission policy to accept any non-empty
`sessionID` while a session is active — **breaks cross-session isolation**: it
cannot distinguish "my sub-agent child whose link is not indexed yet" from "a
genuinely unrelated session," and a regression test (`ignores realtime
permissions from another session`) proves that distinction matters.

There is **no reliable synchronous discriminator**: the `permission.asked`
payload carries `sessionID`, `tool.messageID`, `callID` — but **no `parentID`**,
and the plugin keeps no synchronous child→parent session map other than the very
link (`_child_session_task_parts`) that is missing during the race.

So the fix keeps the **strict filter** and adds a **buffered deferred replay**:
a rejected sub-agent permission is parked and re-evaluated after each event
batch, by which point the parent task part has been indexed.

Files changed:

- `lua/opencode/ui/event_scope.lua`
- `lua/opencode/ui/permission_window.lua`
- `lua/opencode/ui/renderer.lua`
- `lua/opencode/ui/renderer/events.lua`

### 1. Keep strict scope; buffer on reject

`should_handle` still uses `belongs_to_active_session` for `permission.asked` /
`permission.updated`, so a foreign-session permission is still rejected. But when
an **askable** permission is rejected, instead of dropping it, it is handed to
`permission_window.buffer_unscoped(properties)`. The buffer
(`M._unscoped_buffer`) is keyed by permission id and updated in place, so a later
`permission.updated` refreshes the payload rather than duplicating it.

### 2. Replay after each event batch

The event_manager emits `custom.emit_events.finished` after every batch of
events is processed — i.e. **after** any `message.part.updated` in that batch had
its chance to index the parent task part. `renderer.on_emit_events_finished`
now calls `permission_window.retry_buffered`, which re-checks each buffered
permission against `belongs_to_active_session` and, for any that now pass,
removes it from the buffer and forwards it through `events.on_permission_updated`
(the normal display path). Replay calls the handler **directly** rather than
re-emitting, so it cannot re-enter the buffer.

The buffer persists **across** batches: if the parent task part arrives in a
*later* batch than the permission, the next `custom.emit_events.finished` still
recovers it. This is essential — a single post-batch retry would miss the
cross-batch case.

### 3. Drop on reply (both paths)

When a permission is resolved, its buffer entry must not linger and later replay
a permission the server already closed:

- `events.on_permission_replied` calls `permission_window.drop_buffered(id)`.
- A `permission.replied` that is **itself scope-filtered** (its child session is
  not active) is cleaned up inside `should_handle`: it calls `mark_resolved(id)`
  and `drop_buffered(id)` locally even though the event is rejected. Without
  this, a buffered entry could survive its own resolution and be resurrected by a
  later `retry_buffered`.

### 4. Lifecycle / no leak

`_unscoped_buffer` is cleared in `permission_window.clear_all`, which runs on
renderer reset — and `renderer.on_session_changed` → `reset()` → `clear_all()`
clears it on every session switch, so entries for an old session do not
accumulate. Permission ids are unique per ask, so a cleared id is never needed
again.

### 5. Inbound observability

`should_handle` now emits a `log.debug` line for every `permission.*` event,
recording the event type, the deciding `id` / `sessionID` / active session, and
whether it was handled. A future drop is now directly visible in the debug log —
the diagnostic gap that hid this bug is closed.

### Resulting flow

```mermaid
sequenceDiagram
    autonumber
    participant S as Server (opencode)
    participant ES as event_scope.should_handle
    participant PW as permission_window
    participant RS as render_state
    participant UI as permission UI

    S-->>ES: permission.asked (sessionID = child)
    ES->>ES: belongs_to_active_session → false
    ES->>PW: buffer_unscoped(permission)
    Note over PW: parked in _unscoped_buffer[id]

    S-->>ES: message.part.updated (parent task part)
    ES->>RS: set_part → index child↔task-part link

    S-->>ES: custom.emit_events.finished (batch done)
    ES->>PW: retry_buffered()
    PW->>PW: belongs_to_active_session(permission) → true now
    PW->>UI: on_permission_updated(permission)
    Note over UI: dialog shown — user can answer

    alt reply happens (any path)
        S-->>ES: permission.replied
        ES->>PW: drop_buffered(id) (+ mark_resolved if filtered)
        Note over PW: buffer entry removed; never resurrected
    end
    Note over S,UI: child deferred resolved exactly once ⇒ no hang
```

---

## Why this is correct (and minimal)

- **No hang.** A sub-agent permission that scope rejects is no longer lost: it is
  buffered and replayed once the parent task part is indexed (same batch or a
  later one), so the prompt appears and the user can answer. The server-side
  deferred is resolved exactly once.

- **Cross-session isolation preserved.** The filter stays strict
  (`belongs_to_active_session`). A genuinely foreign-session permission is
  rejected *and* buffered, but `retry_buffered` re-checks scope on every batch
  and **never** forwards it, because it never starts belonging to the active
  session. The `ignores realtime permissions from another session` test passes
  unchanged.

- **No stale replay.** Every resolution path drops the buffered id — including a
  `permission.replied` that is itself scope-filtered — so a resolved permission
  cannot be resurrected by a later replay.

- **No leak.** `_unscoped_buffer` is cleared on renderer reset and on every
  session switch; ids are unique per ask.

- **Observable.** Inbound `permission.*` events are now logged at the scope gate,
  so any future drop is diagnosable directly from the debug log.

### Relationship to bug 1

The two fixes are orthogonal and complementary. Bug 1 governs what happens
**after** a prompt is shown and answered (resolved-id set, benign 404). Bug 2
governs whether the prompt is **shown at all** (strict filter + buffered replay).
A sub-agent now reliably (a) surfaces its permission prompt even under the
ordering race, and (b) answers it without `PermissionNotFoundError` or hang.

### Why not fix it server-side

Adding `parentID` to the `permission.*` event payload would let the client
decide membership synchronously and delete the buffer entirely. That is a clean
**upstream** complement but is **not required**: the drop is a client-side
ordering race and is fully fixed in the plugin regardless.
