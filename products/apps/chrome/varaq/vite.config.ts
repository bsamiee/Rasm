import { chromeExtension } from '@rasm/web-extension/vite.node';
import type { UserConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const config: UserConfig = chromeExtension();

export default config;
