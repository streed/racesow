# Racesow stats collector — tails the game server's race event log and
# topscores files and pushes results to the web service's ingest API.
# Zero npm dependencies, so no install step.
FROM node:22-alpine@sha256:a9cd9bac76cf2396abf14ff0d1c3671a8175fe577ce350e62ab0fc1678050176

WORKDIR /app
COPY package.json collector.js ./

ENV NODE_ENV=production
CMD ["node", "collector.js"]
