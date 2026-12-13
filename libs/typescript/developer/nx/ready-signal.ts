import { createRequire } from 'node:module';
import type { emitReadySignal } from '@nx/devkit';
import type { Plugin, PreviewServer, ViteDevServer } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const signal = ({ httpServer }: ViteDevServer | PreviewServer): void => {
    httpServer?.once('listening', () => {
        const load: (id: '@nx/devkit') => { readonly emitReadySignal: typeof emitReadySignal } = createRequire(import.meta.url);
        load('@nx/devkit').emitReadySignal(httpServer);
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const readySignal = (): Plugin => ({ name: 'nx-ready-signal', sharedDuringBuild: true, api: { nx: { readySignal: true } }, configureServer: signal, configurePreviewServer: signal });

// --- [EXPORTS] -------------------------------------------------------------------------

export { readySignal };
