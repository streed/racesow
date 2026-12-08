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

CMD ["node", "announcer.js"]
