"""Plug frappe v16's Flow relay into v15's socketio server. Run from the bench dir. Idempotent."""
import io

RELAY = "apps/frappe/realtime/flow_handlers.js"
HANDLERS = "apps/frappe/realtime/handlers/frappe_handlers.js"
AUTH = "apps/frappe/realtime/middlewares/authenticate.js"


def read(p):
    return io.open(p, encoding="utf-8").read()


def write(p, s):
    io.open(p, "w", encoding="utf-8").write(s)


# v15 has no frappe.realtime.has_permission; can_subscribe_doc is the same check
s = read(RELAY)
s = s.replace('"/api/method/frappe.realtime.has_permission"', '"/api/method/frappe.realtime.can_subscribe_doc"')
s = s.replace("name: session,\n", "docname: session,\n")
assert "can_subscribe_doc" in s and "docname: session" in s, "relay changed upstream"
write(RELAY, s)

s = read(HANDLERS)
if "FLOW_RELAY" not in s:
    head = "function frappe_handlers(realtime, socket) {\n"
    assert head in s, "frappe_handlers signature changed"
    hook = head + """	// FLOW_RELAY
	socket.frappe_request = (path, params) => {
		const headers = { "X-Frappe-Site-Name": socket.site_name };
		if (socket.authorization_header) headers.Authorization = socket.authorization_header;
		else headers.Cookie = `sid=${socket.sid}`;
		return fetch(`${get_url(socket, path)}?${new URLSearchParams(params)}`, { headers });
	};
	flow_handlers(socket);

"""
    s = 'const flow_handlers = require("../flow_handlers");\nconst { get_url } = require("../utils");\n' + s.replace(head, hook, 1)
    write(HANDLERS, s)

# undo the old nginx-era bypass: the proxy keeps Host == Origin
s = read(AUTH)
if "if (false) {" in s:
    write(AUTH, s.replace("if (false) {", "if (get_hostname(socket.request.headers.host) != get_hostname(socket.request.headers.origin)) {"))
print("REALTIME_WIRED")
