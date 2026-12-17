# Racesow Discord announcer — posts new race records to a Discord webhook.
# Zero npm dependencies: the announcer polls the stats API (GET /api/records)
# over fetch(), so there is no native addon to compile.
FROM node:20-bookworm-slim@sha256:6c51af7dc83f4708aaac35991306bca8f478351cfd2bda35750a62d7efcf05bb

ENV NODE_ENV=production
WORKDIR /app

COPY package.json package-lock.json* ./
RUN npm install --omit=dev

COPY announcer.js ./

ENV STATE_PATH=/state/announcer.json

# Non-root: the only write path is the state file. Pre-create /state owned by
# node so a FRESH named volume inherits that ownership (an existing root-owned
# volume must be chowned once; see deploy notes).
RUN mkdir -p /state && chown node:node /state
USER node

CMD ["node", "announcer.js"]
