#!/usr/bin/env bash
# Frappe socketio (9000) + single-port proxy (8080). No systemd/nginx needed. Idempotent.
set -uo pipefail
BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-site1.local}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$BENCH_DIR" || exit 1

# undo the earlier nginx/systemd layout if this machine still has it
if [ -e /etc/nginx/sites-enabled/erpnext-flow ]; then
  sudo -n rm -f /etc/nginx/sites-enabled/erpnext-flow
  sudo -n systemctl stop nginx >/dev/null 2>&1
  if [ -f /etc/systemd/system/erpnext.service.bak-8000 ]; then
    sudo -n cp /etc/systemd/system/erpnext.service.bak-8000 /etc/systemd/system/erpnext.service
    sudo -n systemctl daemon-reload
    sudo -n systemctl restart erpnext
  fi
fi
sudo -n systemctl disable --now erpnext-socketio >/dev/null 2>&1

RT=on
loud() { echo "!!!!!!!! FLOW REALTIME: $*" >&2; echo "::warning::FLOW REALTIME: $*"; }

bench set-config -g webserver_port 8000 >/dev/null
# socketio authenticates over loopback instead of going back out through the tunnel
bench set-config -g webserver_host 127.0.0.1 >/dev/null

# [s] keeps pkill from matching unrelated callers; the second pattern also ends the respawn loop
pkill -f 'node apps/frappe/[s]ocketio.js'
pkill -f 'logs/flow_[p]roxy.js'
sleep 1
mkdir -p logs
command -v node >/dev/null 2>&1 || { RT=off; loud "node not found"; }
mkdir -p apps/frappe/realtime
if [ ! -s apps/frappe/realtime/flow_handlers.js ]; then
  cat > apps/frappe/realtime/flow_handlers.js <<'JSRELAY'
// Copyright (c) 2026, Frappe Technologies and contributors
// License: MIT. See LICENSE

// Relays flow server events (Redis channel `harness:<site>:<session>`) to subscribed
// browsers from Frappe's socketio process, so no Python worker is held for a run.

const { createHash } = require("crypto");
const node_utils = require("../node_utils");

const EVENT = "flow:event";
const RESYNC = "flow:resync";
const RESUBSCRIBE = "flow:resubscribe";
const RESYNC_ALL = "harness-resync:all";
const RESYNC_SITE = "harness-resync:site:";
const ACCESS_SITE = "flow-access:";
const GUEST_CHECK = "/api/method/frappe.flow.api.guest.can_stream";
const SESSION_NAME = /^[\w.-]{1,140}$/;

// channel -> { site, session, nsp, sockets, ready }; the socket.io room is the channel
const subscriptions = new Map();
// site -> promise of its resync and access channels being subscribed
const siteWatches = new Map();
let connecting = null;

function flow_handlers(socket) {
	socket.flow_sessions = new Set();

	socket.on("flow:subscribe", (session, token, ack) => {
		// only a guest chat is opened by a token
		if (typeof token === "function") [token, ack] = [null, token];
		subscribe(socket, session, token)
			.catch((err) => {
				console.warn("flow: subscribe failed", err);
				return false;
			})
			.then((ok) => typeof ack === "function" && ack({ subscribed: ok }));
	});

	socket.on("flow:unsubscribe", (session) => {
		if (valid_name(session)) release(socket, session);
	});

	socket.on("disconnect", () => {
		for (const session of [...socket.flow_sessions]) release(socket, session);
	});
}

// The ack must not beat the Redis subscription, or a run started on it loses events.
async function subscribe(socket, session, token) {
	if (!valid_name(session) || !(await can_stream(socket, session, token))) return false;
	// a socket that left meanwhile has already run its release
	if (!socket.connected) return false;
	const channel = channel_for(socket, session);
	let entry = subscriptions.get(channel);
	if (!entry) {
		entry = { site: site_of(socket), session, nsp: socket.nsp, sockets: new Set() };
		entry.ready = listen(channel, entry.site).catch((err) => {
			if (subscriptions.get(channel) === entry) subscriptions.delete(channel);
			throw err;
		});
		subscriptions.set(channel, entry);
	}
	entry.sockets.add(socket);
	socket.flow_sessions.add(session);
	socket.join(channel);
	try {
		await entry.ready;
	} catch (err) {
		release(socket, session);
		throw err;
	}
	return true;
}

// Asked with the caller's own credentials on the site the socket authenticated against. Every
// guest chat is Guest's, so the token its start gave opens it. The site is sent the token's
// hash: the address of a GET may be logged.
async function can_stream(socket, session, token) {
	const response =
		typeof token === "string" && token
			? await socket.frappe_request(GUEST_CHECK, { session, token_hash: sha256(token) })
			: await socket.frappe_request("/api/method/frappe.realtime.has_permission", {
					doctype: "Flow Session",
					name: session,
			  });
	if (!response.ok) return false;
	const { message } = await response.json();
	return message === true;
}

async function listen(channel, site) {
	const client = await connect();
	await client.subscribe(channel, deliver);
	await watch_site(site);
}

function deliver(message, channel) {
	const entry = subscriptions.get(channel);
	const event = parse(message);
	if (entry && event) entry.nsp.to(channel).emit(EVENT, event);
}

// The daemon asks for a resync when it had to drop events, naming the sessions if it can;
// the site says when someone may have lost access to a session.
function watch_site(site) {
	if (!siteWatches.has(site)) {
		const watch = connect()
			.then((client) =>
				Promise.all([
					client.subscribe(RESYNC_SITE + site, resync),
					client.subscribe(RESYNC_ALL, resync),
					client.subscribe(ACCESS_SITE + site, recheck),
				])
			)
			.catch((err) => {
				siteWatches.delete(site);
				throw err;
			});
		siteWatches.set(site, watch);
	}
	return siteWatches.get(site);
}

// The site names who lost a view (no one, for an everyone share) and the session's owner. The
// owner is never asked; anyone who may have lost access stays only if the site says yes. One
// who leaves is told, so their page asks again: it resumes, or says live updates stopped.
async function recheck(message, channel) {
	const notice = parse(message);
	if (!notice || !valid_name(notice.session)) return;
	const site = channel.slice(ACCESS_SITE.length);
	for (const entry of [...subscriptions.values()]) {
		if (entry.site !== site || entry.session !== notice.session) continue;
		for (const socket of [...entry.sockets]) {
			if (socket.user === notice.owner) continue;
			if (notice.user && socket.user !== notice.user) continue;
			const allowed = await can_stream(socket, notice.session).catch(() => false);
			if (allowed) continue;
			release(socket, notice.session);
			socket.emit(RESUBSCRIBE, { session: notice.session });
		}
	}
}

function resync(message, channel) {
	const notice = parse(message);
	if (!notice) return;
	const site = channel === RESYNC_ALL ? null : channel.slice(RESYNC_SITE.length);
	const named = Array.isArray(notice.session_ids) ? new Set(notice.session_ids) : null;
	for (const [room, entry] of subscriptions) {
		if ((site && entry.site !== site) || (named && !named.has(entry.session))) continue;
		entry.nsp.to(room).emit(RESYNC, { session: entry.session });
	}
}

function release(socket, session) {
	if (!socket.flow_sessions.delete(session)) return;
	const channel = channel_for(socket, session);
	socket.leave(channel);
	const entry = subscriptions.get(channel);
	if (!entry) return;
	entry.sockets.delete(socket);
	if (entry.sockets.size) return;
	subscriptions.delete(channel);
	// queued behind a subscribe still in flight
	connect()
		.then((client) => client.unsubscribe(channel))
		.catch(() => {});
}

// One connection for the process; node-redis re-subscribes its channels after a reconnect.
function connect() {
	if (!connecting) {
		const kind = node_utils.get_conf().flow_redis_url ? "flow_redis_url" : "redis_queue";
		const client = node_utils.get_redis_subscriber(kind);
		client.on("error", (err) => console.warn("flow: redis error", err.message));
		let ready = false;
		client.on("ready", () => {
			// Pub/sub cannot replay events missed while this connection was down.
			if (ready) resync("{}", RESYNC_ALL);
			ready = true;
		});
		connecting = client.connect().then(
			() => client,
			(err) => {
				connecting = null;
				throw err;
			}
		);
	}
	return connecting;
}

function parse(message) {
	try {
		const value = JSON.parse(message);
		return value && typeof value === "object" ? value : null;
	} catch {
		return null;
	}
}

const sha256 = (text) => createHash("sha256").update(text).digest("hex");
const valid_name = (session) => typeof session === "string" && SESSION_NAME.test(session);
// the site the socket authenticated against, where can_stream is answered
const site_of = (socket) => socket.site_name;
const channel_for = (socket, session) => `harness:${site_of(socket)}:${session}`;

module.exports = flow_handlers;
JSRELAY
  echo "RELAY_WRITTEN bytes=$(wc -c < apps/frappe/realtime/flow_handlers.js)"
fi
[ -s apps/frappe/realtime/flow_handlers.js ] || { RT=off; loud "relay file missing after write"; }
WIRE="skip"
if [ "$RT" = on ]; then
  WIRE="$(python3 "$HERE/wire_handlers.py" 2>&1 | tail -2 | tr '\n' ' ')"
  case "$WIRE" in *REALTIME_WIRED*) WIRE="ok" ;; *) RT=off; loud "could not wire the relay: $WIRE" ;; esac
fi

if [ "$RT" = on ]; then
  bench set-config -g socketio_port 9000 >/dev/null
  # an older socketio process keeps the port and serves without the relay: replace it
  pkill -f "apps/frappe/socketio.js" >/dev/null 2>&1 || true
  for _ in $(seq 1 10); do
    pgrep -f "apps/frappe/socketio.js" >/dev/null 2>&1 || break
    sleep 1
  done
  (command -v fuser >/dev/null 2>&1 && fuser -k 9000/tcp >/dev/null 2>&1) || true
  sleep 1
  setsid nohup node apps/frappe/socketio.js >logs/socketio.log 2>&1 </dev/null &
  sleep 2
  echo "SOCKETIO_LOG $(tail -2 logs/socketio.log 2>/dev/null | tr '\n' ' ')"
else
  bench set-config -g socketio_port 0 >/dev/null
fi

PROXY=off
if command -v node >/dev/null 2>&1 && cp "$HERE/flow_proxy.js" logs/flow_proxy.js; then
  SITE="$SITE" setsid nohup bash -c 'while :; do node logs/flow_proxy.js; sleep 2; done' >logs/flow_proxy.log 2>&1 </dev/null &
  for _ in $(seq 1 30); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:8080/api/method/ping)" = 200 ] && { PROXY=on; break; }
    sleep 1
  done
fi

S=000
if [ "$RT" = on ] && [ "$PROXY" = on ]; then
  for _ in $(seq 1 30); do
    S=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 'http://127.0.0.1:8080/socket.io/?EIO=4&transport=polling')
    [ "$S" = 200 ] && break
    sleep 1
  done
fi
echo "REALTIME=$RT PROXY=$PROXY SOCKET_VIA_PROXY=$S RELAY_FILE=$([ -f apps/frappe/realtime/flow_handlers.js ] && echo yes || echo no) NODE=$(command -v node || echo none) WIRE=$WIRE SOCKET_9000=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 'http://127.0.0.1:9000/socket.io/?EIO=4&transport=polling')"
echo "::notice::REALTIME=$RT RELAY_FILE=$([ -f apps/frappe/realtime/flow_handlers.js ] && echo yes || echo no) NODE=$(command -v node || echo none) WIRE=$WIRE SOCKET_9000=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 'http://127.0.0.1:9000/socket.io/?EIO=4&transport=polling')"
[ "$PROXY" = on ] || loud "proxy is down, serve the site on 8000"
[ "$S" = 200 ] || { loud "live replies are OFF"; tail -20 logs/socketio.log logs/flow_proxy.log 2>/dev/null; exit 1; }
