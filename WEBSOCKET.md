# Live status protocol

Use `GET /events` over WSS for session status and `POST /rpc` for commands and saved history. Tailscale Serve terminates TLS. The bridge listens on loopback port 4318; set `AUTOLITH_BRIDGE_PORT` to select another port.

Send `Authorization: Bearer <companion-token>` on both endpoints. The bridge authenticates before the WebSocket upgrade and rejects browser Origin headers. Capabilities include `eventStreamVersion: 1` and `backendTransport: "management-rpc"`.

## Subscription

Send one text message within ten seconds of the upgrade:

\```json
{"operation":"subscribe","id":"session-id"}
\```

Each socket watches one session. Open a new socket to change sessions. The session ID must be nonempty and at most 1,024 UTF-8 bytes. Optional `epoch` must be a string; optional `after` must be an integer from 0 through 9007199254740991. These cursors are validated but ignored: each subscription starts with a fresh epoch and current state.

The bridge requests only the selected session's status and transcript source description. Replay segment identities, sizes, nanosecond modification/change times, and live local-operation context determine the source revision without reading message history. For backend installation and gateway configuration, see [README.md](README.md#companion-bridge).

The bridge follows the world server's change feed, the read-only `:watch-world` subscription Autolith's own sidebar uses. It finds the world's loopback port and token in `<state-root>/world/endpoints/world.sexp` on each connection and reconnects with delays bounded at 30 seconds. A change notice, or a change in the bridge's outbox, starts a request at once; requests start at most once a second and never overlap, and a slow refresh runs every 30 seconds. While the feed is unavailable, or with an explicit management REPL, the bridge requests every two seconds instead.

## Snapshots

A snapshot carries `version: 1`, `type: "snapshot"`, `sessionID`, `epoch`, `sequence`, `status`, `transcriptRevision`, and `activity: []`. The first request of a subscription always sends one; later requests send one only when status or revision differ from the last. The revision includes durable outbox and read-state changes. The client synchronizes history when this revision changes or a new stream epoch starts. Legacy snapshots without a revision still trigger synchronization. Sequence numbers start at 1 and increase within the connection's epoch.

Fetch conversation history separately through RPC.

## Streamed text

Once the app has its first snapshot and while the session's channel runs, the bridge also attaches to it as a structured client that answers approvals but evaluates and presents nothing (`:approves-p t`), using the channel's loopback port and token from `<state-root>/world/endpoints/channels/<id>.sexp`. It forwards the assistant's `(:text :delta ...)` packets as events whose payload `event` has `role: "assistant"` and a draft `id`:

- `kind: "draft"` starts a draft row with `text`.
- `kind: "draft-append"` appends `text` to the row with that `id`.
- `kind: "draft-end"` marks it complete, once the text is a durable record or the channel's work finished.

Pieces are sent at most every 100 ms and a draft stops growing at 256 KiB. The app keeps a completed draft below the transcript until the transcript shows a message beginning with the same text, or for 20 seconds. A channel that is not running, or that drops the stream, is tried again after 5 seconds. Clients that ignore unknown kinds see only snapshots.

## Approvals

While that client is attached, a session in ask mode asks before running a command or an unsandboxed tool call instead of classifying it on its own. Each request arrives as an event of `kind: "approval"` whose payload `approval` has an `id`, a `kind` such as `command` or `external-tool`, a `title`, an `entry` describing the request, and `options`, each with a `value` and a `description` (for a command: `auto`, `once`, `always`, `sandbox` when available, `full` and `deny`). `kind: "approval-settled"` carries the `id` and the chosen `value`, empty when the request was dismissed, and follows whichever answer won: from the app, a terminal on the computer or another client.

Answer with RPC, `{"operation": "approval-answer", "id": SESSION, "approval": ID, "value": VALUE}`. The bridge sends it over a short connection of its own and replies `{"ok": true, "accepted": BOOL}`; `accepted` is false when the request was already settled or does not offer that value. When the stream's client detaches, for example because the app went to the background, the channel stops waiting on it: a request nobody else can answer is refused, and the app receives `approval-settled` with an empty value. `capabilities` reports `approvals: true` when the bridge can do this.
A missing session or backend failure produces an error and closes the connection. Error text is bounded to 4,096 characters.

## Limits and lifecycle

The bridge admits four simultaneous streams separately from HTTP operation slots. Incoming WebSocket messages are limited to 8,192 bytes and pending sends to 2 MiB. Closing a stream cancels its timer, its change-feed observer, its channel client and its outstanding backend request context.

The bridge sends pings every 15 seconds and closes connections whose last matching pong is over 45 seconds old. The app closes its socket in the background and reconnects in the foreground with retry delays bounded at 30 seconds.

## Validation

Run `swift test`. Event-stream tests cover subscription validation, authentication and Origin rejection, upgrade-byte handoff, successive polling snapshots with a stable epoch, independent stream admission, HTTP connection reuse, the world change feed's endpoint record, request frame, notices and refusal, and the channel text stream's character-counted frames and packets. Client tests cover revision-based invalidation, replacement snapshots, sequence gaps and epoch changes, compatibility events, activity bounds, and drafts.
