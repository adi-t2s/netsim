// The real entry point over stdio, as Claude Code or Claude desktop runs it, against a fake router.
import { test } from "node:test";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { fakeRouter, TOKEN } from "./helpers.mjs";

const ENTRY = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../dist/index.js");

test("dist/index.js speaks MCP over stdio and reads NETSIM_URL / NETSIM_TOKEN", async () => {
  const fake = await fakeRouter(() => ({ json: { time: "2026-12-04T14:30:10.000Z", rules: [], warnings: [] } }));
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [ENTRY],
    env: { PATH: process.env.PATH ?? "", NETSIM_URL: fake.url + "/", NETSIM_TOKEN: TOKEN },
    stderr: "pipe",
  });
  let stderr = "";
  transport.stderr?.on("data", (d) => (stderr += d));
  const client = new Client({ name: "stdio-test", version: "0" });
  try {
    await client.connect(transport);
    assert.equal(client.getServerVersion()?.name, "netsim-mcp");
    assert.match(client.getInstructions() ?? "", /reset_network/);
    const r = await client.callTool({ name: "get_status", arguments: {} });
    assert.equal(r.content[0].text, "Network is clean: no active rules (router time 14:30:10 UTC).");
    assert.equal(fake.requests[0].url, "/api/v1/status");
    assert.equal(fake.requests[0].headers.authorization, `Bearer ${TOKEN}`);
  } finally {
    await client.close();
    await fake.close();
  }
  assert.match(stderr, /netsim-mcp 0\.1\.0: router http:\/\/127\.0\.0\.1:\d+\/api\/v1/);
  assert.ok(!stderr.includes(TOKEN), "token printed to stderr");
});
