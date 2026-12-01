// Part 1 stand-in for API Gateway: prints every webhook LiteLLM sends.
// Runs in the `webhook-echo` container (see compose.yaml). No dependencies.
import { createServer } from "node:http";

const port = Number(process.env.PORT ?? 8080);

createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => (body += chunk));
  req.on("end", () => {
    let pretty = body;
    try {
      pretty = JSON.stringify(JSON.parse(body), null, 2);
    } catch {
      // not JSON: print as-is
    }
    console.log(`\n=== ${new Date().toISOString()} ${req.method} ${req.url}\n${pretty}`);
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end('{"ok":true}');
  });
}).listen(port, () => console.log(`webhook-echo listening on :${port}`));
