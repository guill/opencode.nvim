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
