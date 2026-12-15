FROM node:22-alpine
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund && mkdir -p /data/calls && chown node:node /data/calls
COPY src ./src
ENV NODE_ENV=production PORT=8080 CALLS_STATE_DIR=/data/calls
USER node
EXPOSE 8080
VOLUME ["/data/calls"]
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s CMD node -e 'fetch("http://127.0.0.1:8080/v1/calls/config",{headers:{authorization:"Bearer "+process.env.CALLS_CLIENT_TOKEN}}).then(async r=>process.exit(r.ok&&(await r.json()).configured?0:1)).catch(()=>process.exit(1))'
CMD ["node", "src/index.js"]
