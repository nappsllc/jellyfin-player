// Runs demo-server/worker.js (a Cloudflare Worker) as a plain Node HTTP server,
// so CI can point the app in the Simulator at it to take README screenshots.
// Usage: node .github/scripts/serve-demo.mjs [port]
import http from "node:http";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const src = path.join(here, "../../demo-server/worker.js");
// worker.js uses `export default`; copy it to .mjs so Node loads it as an ES module.
const tmp = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "jp-demo-")), "worker.mjs");
fs.copyFileSync(src, tmp);
const worker = (await import(pathToFileURL(tmp))).default;

const port = Number(process.argv[2] || 8787);
http.createServer(async (req, res) => {
  const chunks = [];
  for await (const c of req) chunks.push(c);
  const body = chunks.length && !["GET", "HEAD"].includes(req.method) ? Buffer.concat(chunks) : undefined;
  const request = new Request(`http://127.0.0.1:${port}${req.url}`, { method: req.method, headers: req.headers, body });
  const response = await worker.fetch(request);
  res.writeHead(response.status, Object.fromEntries(response.headers));
  res.end(req.method === "HEAD" ? undefined : Buffer.from(await response.arrayBuffer()));
}).listen(port, "127.0.0.1", () => console.log(`Demo server on http://127.0.0.1:${port}`));
