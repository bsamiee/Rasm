import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { browser: { worker: { format: 'es' }, optimizeDeps: { entries: [fileURLToPath(import.meta.resolve('@rasm/pdf/worker/runner.worker'))], include: ['ppu-paddle-ocr/web'], exclude: ['mupdf'] } } } });
