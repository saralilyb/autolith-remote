# Live status protocol

Use `GET /events` over WSS for session status and `POST /rpc` for commands and saved history. Tailscale Serve terminates TLS. The bridge listens on loopback port 4318; set `AUTOLITH_BRIDGE_PORT` to select another port.

Send `Authorization: Bearer <companion-token>` on both endpoints. The bridge authenticates before the WebSocket upgrade and rejects browser Origin headers. Capabilities include `eventStreamVersion: 1` and `backendTransport: "management-rpc"`.

## Subscription

Send one text message within ten seconds of the upgrade:

```json
{"operation":"subscribe","id":"session-id"}
```

Each socket watches one session. Open a new socket to change sessions. The session ID must be nonempty and at most 1,024 UTF-8 bytes. Optional `epoch` must be a string; optional `after` must be an integer from 0 through 9007199254740991. These cursors are validated but ignored: each subscription starts with a fresh epoch and current state.

The bridge requests only the selected session's status and transcript source description. Replay segment identities, sizes, nanosecond modification/change times, and live local-operation context determine the source revision without reading message history. For backend installation and gateway configuration, see [README.md](README.md#companion-bridge).

The bridge asks the authenticated management connection for the world's loopback address and server ID. It checks that ID in the native protocol v2 handshake before subscribing to `:world-changed`. Each native frame starts with a four-byte big-endian UTF-8 byte count. The bridge limits incoming frames to 32 MiB.

A change notice or an outbox change triggers a snapshot request. Requests start at most once a second, never overlap and refresh at least every 30 seconds. If the feed goes down, the bridge polls every two seconds and reconnects with a backoff of up to 30 seconds. With an explicit management REPL, the bridge uses polling alone.

## Snapshots

A snapshot carries `version: 1`, `type: "snapshot"`, `sessionID`, `epoch`, `sequence`, `status`, `transcriptRevision`, and `activity: []`. The first request of a subscription always sends one; later requests send one only when status or revision differ from the last. The revision includes durable outbox and read-state changes. The client synchronizes history when this revision changes or a new stream epoch starts. Legacy snapshots without a revision still trigger synchronization. Sequence numbers start at 1 and increase within the connection's epoch.

Fetch conversation history separately through RPC.

## Streamed text

After sending the first snapshot of a running session, the bridge subscribes to the channel on its own connection to the same world. Watching a saved session does not start it. The bridge reads the initial active assistant stream and follows `:transcript` inserts, appends and replacements by record ID. It checks Unicode character offsets and keeps a draft open across partial replacements. It forwards only assistant text as events whose payload `event` has `role: "assistant"` and a draft `id`:

- `kind: "draft"` starts a draft row with `text`.
- `kind: "draft-append"` appends `text` to the row with that `id`.
- `kind: "draft-end"` marks it complete, once the text is a durable record or the channel's work finished.

Pieces are sent at most every 100 ms and a draft stops growing at 256 KiB. The app keeps a completed draft below the transcript until the transcript shows a message beginning with the same text, or for 20 seconds. The bridge retries a dropped stream after 5 seconds. It waits for a running status before following a stopped channel. Clients that ignore unknown kinds see only snapshots.

## Approvals

The channel subscription negotiates `:approvals` and watches all three interaction topics. It requests neither Lisp evaluation nor debugger access. In ask mode, the app can answer command and external tool requests while this subscription is attached.

Each `approval` event carries `payload.approval` with an opaque `id`, a `kind` such as `command` or `external-tool`, a `title`, an `entry` describing the request and `options` with a `value` and `description`. The bridge reads the original request for the exact revision before offering a choice. If that request exceeds the app's 16 KiB display limit, only refusal is available. Review the full request in the terminal.

Answer with `{"operation": "approval-answer", "id": SESSION, "approval": ID, "value": VALUE}` over RPC. The bridge sends the choice once on the same native subscription, using the original interaction ID and revision. It replies `{"ok": true, "accepted": BOOL}`. A stale ID, another session's ID, an unavailable choice or a competing answer returns false. If delivery cannot be confirmed, check the session before trying anything further.

An `approval-settled` event carries the opaque `id` and the app's confirmed `value`. The value is empty when another client answered, the request changed or the subscription ended. Autolith stops waiting on a detached client and refuses a pending request when no eligible client remains. The capabilities response includes `approvals: true` when using the world server.

A missing session or backend failure produces an error and closes the connection. Error text is bounded to 4,096 characters.

## Limits and lifecycle

The bridge admits four simultaneous streams separately from HTTP operation slots. Incoming WebSocket messages are limited to 8,192 bytes and pending sends to 2 MiB. Closing a stream cancels its timer, its change-feed observer, its channel client and its outstanding backend request context.

The bridge sends pings every 15 seconds and closes connections whose last matching pong is over 45 seconds old. The app closes its socket in the background and reconnects in the foreground with retry delays bounded at 30 seconds.

## Validation

Run `swift test`. Event-stream tests cover subscription validation, authentication and Origin rejection, upgrade-byte handoff, snapshot polling, independent stream admission and HTTP connection reuse. Native tests cover handshake identity, frame boundaries, event routing, initial snapshots, UTF-8 streaming, replacement packets, stale revisions, display limits and competing approvals. Client tests cover revision-based invalidation, replacement snapshots, sequence gaps, epoch changes, compatibility events, activity bounds and drafts.
