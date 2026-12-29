// Single-port front door for the tunnel: /socket.io -> 9000 (with WebSocket), the rest -> 8000.
const http = require("node:http");
const net = require("node:net");
const PORT = +(process.env.PROXY_PORT || 8080);
const SITE = process.env.SITE || "site1.local";
const is_socket = (url) => url.startsWith("/socket.io") || /\/socket\.io(\/|$)/.test(url);
const target = (url) => (is_socket(url) ? 9000 : 8000);
const headers = (req) => {
	const h = {
		...req.headers, // Host and Origin pass through, so Frappe's origin check stays on
		"x-frappe-site-name": SITE,
		"x-forwarded-proto": req.headers["x-forwarded-proto"] || "http",
	};
	// frappe's realtime rejects a socket whose Origin hostname != Host hostname
	// ("Invalid origin"). Behind the tunnel/desktop proxy the browser may send no
	// Origin at all, so pin it to the Host we already forward.
	if (is_socket(req.url)) {
		h.origin = "http://" + (req.headers.host || SITE);
	}
	return h;
};

const server = http.createServer((req, res) => {
	const up = http.request(
		{ host: "127.0.0.1", port: target(req.url), method: req.method, path: req.url, headers: headers(req) },
		(r) => {
			res.writeHead(r.statusCode, r.headers);
			r.pipe(res);
		}
	);
	up.on("error", () => (res.headersSent ? res.destroy() : res.writeHead(502).end("upstream down")));
	res.on("close", () => up.destroy());
	req.pipe(up);
});

server.on("upgrade", (req, socket, head) => {
	const up = net.connect(target(req.url), "127.0.0.1", () => {
		const h = Object.entries(headers(req)).map(([k, v]) => `${k}: ${v}`);
		up.write(`${req.method} ${req.url} HTTP/1.1\r\n${h.join("\r\n")}\r\n\r\n`);
		up.write(head);
		up.pipe(socket).pipe(up);
	});
	up.on("error", () => socket.destroy());
	socket.on("error", () => up.destroy());
});

server.requestTimeout = 0;
server.listen(PORT, () => console.log(`flow proxy on ${PORT}`));
