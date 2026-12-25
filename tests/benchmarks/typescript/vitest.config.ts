import { platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { benchConfig } from '@rasm/bench/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default benchConfig(import.meta.dirname, { packages: '**/package.json', ...(platform === 'darwin' && { provider: fileURLToPath(new URL('./libraries/macos/provider.config.ts', import.meta.url)) }) });
