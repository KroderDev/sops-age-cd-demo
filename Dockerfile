# syntax=docker/dockerfile:1

FROM node:22-alpine AS builder
WORKDIR /app

COPY package.json ./
COPY src ./src
COPY test ./test

# Run unit tests during the image build so broken artifacts never reach the registry.
RUN npm test

FROM node:22-alpine AS runtime
WORKDIR /app

LABEL io.petrel.secrets-contract="file-json-v1"
ENV NODE_ENV=production \
    PORT=8080

# Create a dedicated non-root user and group with fixed IDs matching host secret ownership.
RUN addgroup -S -g 10001 appgroup \
    && adduser -S -u 10001 -G appgroup appuser

COPY --from=builder --chown=10001:10001 /app/package.json ./
COPY --from=builder --chown=10001:10001 /app/src ./src

# Allow non-root host-aligned UIDs (via Compose `user:`) to read application code while staying read-only.
RUN chmod 0755 /app /app/src && chmod 0644 /app/package.json /app/src/*.js

USER 10001:10001
EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:8080/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]

CMD ["node", "src/server.js"]
