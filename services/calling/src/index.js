import { loadConfig } from './config.js';
import { createGateway } from './gateway.js';

const config = loadConfig();
const log = value => process.stdout.write(`${JSON.stringify(value)}\n`);
const gateway = createGateway({ config, log });
try {
  await gateway.listen();
  log({ event: 'GATEWAY_LISTENING', configured: config.configured, port: config.port, ...(config.errors.length ? { missingOrInvalid: config.errors } : {}) });
} catch { log({ event: 'START_FAILED' }); process.exitCode = 1; await gateway.close(); }
for (const signal of ['SIGTERM', 'SIGINT']) process.once(signal, async () => { await gateway.close(); process.exitCode = 0; });
