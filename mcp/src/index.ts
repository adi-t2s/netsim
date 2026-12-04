#!/usr/bin/env node
// netsim-mcp: stdio MCP server for netsim. Config: NETSIM_URL, NETSIM_TOKEN (and optional NETSIM_TIMEOUT_MS).
// stdout carries JSON-RPC only; diagnostics go to stderr. The token is never printed.
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { NetsimClient, configFromEnv } from "./client.js";
import { createServer, VERSION } from "./server.js";

const cfg = configFromEnv();
const server = createServer(new NetsimClient(cfg));
const missing = [!cfg.baseUrl && "NETSIM_URL", !cfg.token && "NETSIM_TOKEN"].filter(Boolean);
console.error(
  `netsim-mcp ${VERSION}: router ${cfg.baseUrl ?? "(not set)"}` +
    (missing.length ? `; missing ${missing.join(" and ")}, tools will return an error until set` : ""),
);
await server.connect(new StdioServerTransport());
