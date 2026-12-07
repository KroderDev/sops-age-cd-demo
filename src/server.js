"use strict";

const http = require("node:http");
const { DEFAULT_SECRETS_PATH, loadSecrets } = require("./secrets");

/**
 * Send a JSON response with explicit status code and content type.
 * @param {http.ServerResponse} res
 * @param {number} statusCode
 * @param {Record<string, unknown>} payload
 */
function sendJson(res, statusCode, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

/**
 * Create the HTTP server without binding it to a port.
 * Secrets are kept exclusively in process memory (never read from process.env).
 * @param {{ secrets?: Record<string, string> }} [options]
 */
function createServer(options = {}) {
  const runtimeSecrets = Object.freeze({ ...(options.secrets || {}) });

  return http.createServer((req, res) => {
    const method = req.method || "GET";
    const path = (req.url || "/").split("?")[0];

    if (method !== "GET") {
      sendJson(res, 405, { error: "method_not_allowed" });
      return;
    }

    if (path === "/health") {
      sendJson(res, 200, { status: "ok" });
      return;
    }

    if (path === "/info") {
      const secret = typeof runtimeSecrets.DEMO_SECRET === "string" ? runtimeSecrets.DEMO_SECRET : "";
      sendJson(res, 200, {
        environment: process.env.APP_ENV || runtimeSecrets.APP_ENV || "unknown",
        version: process.env.APP_VERSION || runtimeSecrets.APP_VERSION || "dev",
        demo_secret_loaded: secret.length > 0,
        demo_secret_length: secret.length,
      });
      return;
    }

    sendJson(res, 404, { error: "not_found" });
  });
}

if (require.main === module) {
  const secretsPath = process.env.APP_SECRETS_PATH || DEFAULT_SECRETS_PATH;
  let secrets;

  try {
    secrets = loadSecrets(secretsPath);
  } catch (err) {
    console.error(`[startup] ${err.message}`);
    process.exit(1);
  }

  if (!secrets.DEMO_SECRET) {
    console.error(`[startup] Required secret "DEMO_SECRET" is missing or empty in "${secretsPath}".`);
    process.exit(1);
  }

  const port = Number(process.env.PORT || 8080);
  const host = process.env.HOST || "0.0.0.0";
  const server = createServer({ secrets });

  server.listen(port, host, () => {
    console.log(`Server listening on http://${host}:${port}`);
  });

  // Exit promptly on container stop signals instead of waiting for Docker timeout.
  const shutdown = (signal) => {
    console.log(`Received ${signal}, shutting down gracefully...`);
    server.close(() => process.exit(0));
  };

  process.on("SIGTERM", () => shutdown("SIGTERM"));
  process.on("SIGINT", () => shutdown("SIGINT"));
}

module.exports = { createServer };
