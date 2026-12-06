import { createRequire } from 'node:module';
import { join } from 'node:path';
import { env } from 'node:process';
import type { emitReadySignal } from '@nx/devkit';
import type { Plugin, PreviewServer, ViteDevServer } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveDevkit = (root: string): string => {
    try {
        return createRequire(join(root, 'package.json')).resolve('@nx/devkit');
    } catch {
        return '@nx/devkit';
    }
};

const signalWhenListening = ({ httpServer, config: { root } }: ViteDevServer | PreviewServer): void => {
    if (httpServer === null || (env['NX_READY_SIGNAL_SOCKET'] ?? '') === '' || (env['NX_READY_SIGNAL_TASK'] ?? '') === '') {
        return;
    }
    const signal = () => {
        const load: (id: string) => { readonly emitReadySignal: typeof emitReadySignal } = createRequire(import.meta.url);
        load(resolveDevkit(root)).emitReadySignal(httpServer);
    };
    if (httpServer.listening) {
        signal();
        return;
    }
    httpServer.once('listening', signal);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const readySignal = (): Plugin => ({
    name: 'nx-ready-signal',
    sharedDuringBuild: true,
    configureServer: signalWhenListening,
    configurePreviewServer: signalWhenListening,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readySignal };
