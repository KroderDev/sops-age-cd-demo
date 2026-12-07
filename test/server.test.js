"use strict";

const { describe, it, after } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const { createServer } = require("../src/server");
const { parseSecretsContent, loadSecrets } = require("../src/secrets");

describe("Secrets loader", () => {
  it("preserves multiline strings, quotes and Unicode from the JSON output of SOPS", () => {
    const secrets = {
      APP_ENV: "prod",
      DEMO_SECRET: 'line 1: "demo"\nline 2: # ☃ \\n',
    };
    const parsed = parseSecretsContent(JSON.stringify(secrets));
    assert.deepEqual(parsed, secrets);
    assert.equal(Object.isFrozen(parsed), true);
  });

  it("throws an explicit error when the secrets file does not exist", () => {
    assert.throws(
      () => loadSecrets("/tmp/non-existent-secrets-file-xyz"),
      /Secrets file not found at "\/tmp\/non-existent-secrets-file-xyz"/
    );
  });

  it("rejects empty files and JSON payloads with unsupported shapes", () => {
    assert.throws(() => parseSecretsContent("   \n"), /is empty/);
    assert.throws(() => parseSecretsContent("{}"), /contains no entries/);
    assert.throws(() => parseSecretsContent("[]"), /must be a key-value object/);
    assert.throws(() => parseSecretsContent('{"DEMO_SECRET":null}'), /must contain only string values/);
  });

  it("loads secrets from a file on disk and throws on unreadable permissions", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "petrel-secrets-test-"));
    const secretsFile = path.join(tmpDir, "app_secrets");

    try {
      fs.writeFileSync(secretsFile, JSON.stringify({ APP_ENV: "staging", DEMO_SECRET: "file-loaded-secret" }), { mode: 0o400 });
      const loaded = loadSecrets(secretsFile);
      assert.equal(loaded.APP_ENV, "staging");
      assert.equal(loaded.DEMO_SECRET, "file-loaded-secret");

      if (typeof process.getuid === "function" && process.getuid() !== 0) {
        fs.chmodSync(secretsFile, 0o000);
        assert.throws(() => loadSecrets(secretsFile), /is not readable \(EACCES\)/);
      }
    } finally {
      try {
        fs.chmodSync(secretsFile, 0o600);
      } catch {
        // Ignore cleanup permission adjustment errors.
      }
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});

describe("HTTP API", () => {
  const originalEnv = { ...process.env };

  after(() => {
    process.env = originalEnv;
  });

  it("GET /health returns 200 OK", async () => {
    const server = createServer({ secrets: { DEMO_SECRET: "test-secret" } });
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const baseUrl = `http://127.0.0.1:${server.address().port}`;

    try {
      const res = await fetch(`${baseUrl}/health`);
      assert.equal(res.status, 200);
      assert.deepEqual(await res.json(), { status: "ok" });
    } finally {
      await new Promise((resolve) => server.close(resolve));
    }
  });

  it("GET /info reports environment, version, and in-memory secret presence without reading env secrets", async () => {
    process.env.APP_ENV = "staging";
    process.env.APP_VERSION = "a1b2c3d";
    process.env.DEMO_SECRET = "should-be-ignored-from-env";

    const server = createServer({
      secrets: {
        APP_ENV: "staging",
        DEMO_SECRET: "super-sensitive-demo-value",
      },
    });
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const baseUrl = `http://127.0.0.1:${server.address().port}`;

    try {
      const res = await fetch(`${baseUrl}/info`);
      assert.equal(res.status, 200);
      const raw = await res.text();
      assert.equal(raw.includes("super-sensitive-demo-value"), false);
      assert.equal(raw.includes("should-be-ignored-from-env"), false);

      const body = JSON.parse(raw);
      assert.deepEqual(body, {
        environment: "staging",
        version: "a1b2c3d",
        demo_secret_loaded: true,
        demo_secret_length: "super-sensitive-demo-value".length,
      });
    } finally {
      await new Promise((resolve) => server.close(resolve));
    }
  });

  it("GET /info ignores process.env.DEMO_SECRET when secret is not loaded from file", async () => {
    delete process.env.APP_ENV;
    delete process.env.APP_VERSION;
    process.env.DEMO_SECRET = "leaked-env-secret";

    const server = createServer();
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const baseUrl = `http://127.0.0.1:${server.address().port}`;

    try {
      const res = await fetch(`${baseUrl}/info`);
      assert.equal(res.status, 200);
      assert.deepEqual(await res.json(), {
        environment: "unknown",
        version: "dev",
        demo_secret_loaded: false,
        demo_secret_length: 0,
      });
    } finally {
      delete process.env.DEMO_SECRET;
      await new Promise((resolve) => server.close(resolve));
    }
  });

  it("returns 404 for unknown routes and 405 for non-GET methods", async () => {
    const server = createServer();
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const baseUrl = `http://127.0.0.1:${server.address().port}`;

    try {
      const notFound = await fetch(`${baseUrl}/does-not-exist`);
      assert.equal(notFound.status, 404);

      const methodNotAllowed = await fetch(`${baseUrl}/health`, { method: "POST" });
      assert.equal(methodNotAllowed.status, 405);
    } finally {
      await new Promise((resolve) => server.close(resolve));
    }
  });

  it("exits explicitly on startup when /run/secrets/app_secrets is missing", () => {
    const result = spawnSync(process.execPath, [path.join(__dirname, "../src/server.js")], {
      env: {
        ...process.env,
        APP_SECRETS_PATH: "/tmp/definitely-missing-app-secrets-file",
      },
      encoding: "utf8",
    });

    assert.equal(result.status, 1);
    assert.match(result.stderr, /\[startup\] Secrets file not found/);
  });

  it("does not print secret values or keys when startup rejects invalid input", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "petrel-secrets-test-"));
    const secretsPath = path.join(dir, "app_secrets");
    const cases = [
      ['{"DEMO_SECRET": secret_marker_2026}', /\[startup\] Invalid JSON in secrets file/],
      ['{"secret_marker_2026":{"value":"example"}}', /must contain only string values/],
    ];

    try {
      for (const [input, diagnostic] of cases) {
        fs.writeFileSync(secretsPath, input, { mode: 0o600 });
        const result = spawnSync(process.execPath, [path.join(__dirname, "../src/server.js")], {
          env: { ...process.env, APP_SECRETS_PATH: secretsPath },
          encoding: "utf8",
        });
        assert.equal(result.status, 1);
        assert.match(result.stderr, diagnostic);
        assert.doesNotMatch(result.stderr, /secret_m/);
        assert.equal(result.stdout, "");
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});
