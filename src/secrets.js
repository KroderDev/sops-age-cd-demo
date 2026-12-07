"use strict";

const fs = require("node:fs");

const DEFAULT_SECRETS_PATH = "/run/secrets/app_secrets";

/** Parse the JSON object emitted by `sops --decrypt --output-type json`. */
function parseSecretsContent(raw, sourceLabel = DEFAULT_SECRETS_PATH) {
  const text = raw.replace(/^\uFEFF/, "").trim();
  if (!text) {
    throw new Error(`Secrets file "${sourceLabel}" is empty.`);
  }

  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    // V8's parse error can quote the input, including secret values.
    throw new Error(`Invalid JSON in secrets file "${sourceLabel}".`);
  }

  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error(`Secrets JSON in "${sourceLabel}" must be a key-value object.`);
  }
  const values = Object.values(parsed);
  if (values.length === 0) {
    throw new Error(`Secrets file "${sourceLabel}" contains no entries.`);
  }
  if (values.some((value) => typeof value !== "string")) {
    throw new Error(`Secrets JSON in "${sourceLabel}" must contain only string values.`);
  }
  return Object.freeze(parsed);
}

/** Load decrypted secrets from disk/tmpfs into process memory. */
function loadSecrets(filePath = DEFAULT_SECRETS_PATH) {
  let raw;
  try {
    raw = fs.readFileSync(filePath, "utf8");
  } catch (err) {
    if (err && err.code === "ENOENT") {
      throw new Error(
        `Secrets file not found at "${filePath}". Mount the decrypted secrets file at /run/secrets/app_secrets.`
      );
    }
    if (err && (err.code === "EACCES" || err.code === "EPERM")) {
      throw new Error(
        `Secrets file at "${filePath}" is not readable (${err.code}). Verify container UID/GID matches file permissions.`
      );
    }
    throw new Error(`Failed to read secrets file at "${filePath}": ${err ? err.message : "unknown error"}`);
  }

  return parseSecretsContent(raw, filePath);
}

module.exports = {
  DEFAULT_SECRETS_PATH,
  parseSecretsContent,
  loadSecrets,
};
