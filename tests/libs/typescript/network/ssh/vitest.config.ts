import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.partition(import.meta.dirname, () => ({
    unit: { test: { include: ['config.test.ts', 'key.test.ts', 'mux-sftp-protocol.test.ts'], pool: 'threads', isolate: false } },
    integration: { test: { ...vitestConfig.long, globalSetup: ['./global-setup.ts'] } },
}));
