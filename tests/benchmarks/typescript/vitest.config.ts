import { platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.workspace(import.meta.dirname, {
    benchmark: '**/package.json',
    ...(platform === 'darwin' && { provider: fileURLToPath(new URL('./libraries/macos/provider.config.ts', import.meta.url)) }),
});
