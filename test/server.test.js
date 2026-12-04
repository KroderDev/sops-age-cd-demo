"use strict";

const { describe, it, before, after } = require("node:test");
const assert = require("node:assert/strict");
const { createServer } = require("../src/server");

describe("HTTP API", () => {
  let server;
  let baseUrl;
  const originalEnv = { ...process.env };

  before(async () => {
    server = createServer();
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const address = server.address();
    baseUrl = `http://127.0.0.1:${address.port}`;
  });

  after(async () => {
    process.env = originalEnv;
    await new Promise((resolve) => server.close(resolve));
  });

  it("GET /health returns 200 OK", async () => {
    const res = await fetch(`${baseUrl}/health`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.deepEqual(body, { status: "ok" });
  });

  it("GET /info reports environment, version, and secret presence without leaking value", async () => {
    process.env.APP_ENV = "staging";
    process.env.APP_VERSION = "a1b2c3d";
    process.env.DEMO_SECRET = "super-sensitive-demo-value";

    const res = await fetch(`${baseUrl}/info`);
    assert.equal(res.status, 200);
    const raw = await res.text();
    assert.equal(raw.includes("super-sensitive-demo-value"), false);

    const body = JSON.parse(raw);
    assert.deepEqual(body, {
      environment: "staging",
      version: "a1b2c3d",
      demo_secret_loaded: true,
      demo_secret_length: "super-sensitive-demo-value".length,
    });
  });

  it("GET /info handles missing DEMO_SECRET safely", async () => {
    delete process.env.APP_ENV;
    delete process.env.APP_VERSION;
    delete process.env.DEMO_SECRET;

    const res = await fetch(`${baseUrl}/info`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.deepEqual(body, {
      environment: "unknown",
      version: "dev",
      demo_secret_loaded: false,
      demo_secret_length: 0,
    });
  });

  it("returns 404 for unknown routes and 405 for non-GET methods", async () => {
    const notFound = await fetch(`${baseUrl}/does-not-exist`);
    assert.equal(notFound.status, 404);

    const methodNotAllowed = await fetch(`${baseUrl}/health`, { method: "POST" });
    assert.equal(methodNotAllowed.status, 405);
  });
});
