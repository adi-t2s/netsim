// Shared test helpers: an MCP client wired to the server in memory, and a fake netsim router.
import http from "node:http";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { createServer } from "../dist/server.js";
import { NetsimClient, normaliseUrl } from "../dist/client.js";

export const TOKEN = "test-token-6f1c2a9e0b7d4c3a";

/** An MCP client connected to netsim-mcp in memory. cfg goes to NetsimClient. */
export async function mcpClient(cfg) {
  const [a, b] = InMemoryTransport.createLinkedPair();
  const baseUrl = cfg.baseUrl ? normaliseUrl(cfg.baseUrl) : null; // as NETSIM_URL would be
  const server = createServer(new NetsimClient({ timeoutMs: 2000, ...cfg, baseUrl }));
  await server.connect(a);
  const client = new Client({ name: "netsim-mcp-test", version: "0" });
  await client.connect(b);
  return { client, close: async () => { await client.close(); await server.close(); } };
}

/**
 * A fake router on 127.0.0.1. `handler(req, body)` returns {status, json} or {status, text}, or "hang" to never answer.
 * Every request is recorded in `requests`.
 */
export async function fakeRouter(handler) {
  const requests = [];
  const hanging = [];
  const srv = http.createServer((req, res) => {
    let raw = "";
    req.on("data", (c) => (raw += c));
    req.on("end", () => {
      let body;
      try { body = raw ? JSON.parse(raw) : undefined; } catch { body = raw; }
      const rec = { method: req.method, url: req.url, headers: req.headers, body, raw };
      requests.push(rec);
      const out = handler(rec);
      if (out === "hang") { hanging.push(res); return; }
      if (out === "break") {
        // Headers and part of the body, then the connection dies.
        res.writeHead(200, { "Content-Type": "application/json", "Content-Length": "1000" });
        res.write('{"id":"r-1",');
        setTimeout(() => res.socket.destroy(), 20);
        return;
      }
      const payload = out.text ?? JSON.stringify(out.json ?? {});
      res.writeHead(out.status ?? 200, { "Content-Type": out.text ? "text/plain" : "application/json" });
      res.end(payload);
    });
  });
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const port = srv.address().port;
  return {
    url: `http://127.0.0.1:${port}`,
    requests,
    close: () => new Promise((r) => { for (const h of hanging) h.destroy(); srv.closeAllConnections?.(); srv.close(r); }),
  };
}

/** A port on 127.0.0.1 with nothing listening. */
export async function closedPort() {
  const srv = http.createServer();
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const port = srv.address().port;
  await new Promise((r) => srv.close(r));
  return port;
}

export function texts(result) {
  return result.content.map((c) => c.text);
}
