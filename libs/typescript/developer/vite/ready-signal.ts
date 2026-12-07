import { createRequire } from 'node:module';
import { env } from 'node:process';
import type { emitReadySignal } from '@nx/devkit';
import { Predicate } from 'effect';
import type { Plugin, PreviewServer, ViteDevServer } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const signal = ({ httpServer }: ViteDevServer | PreviewServer): void => {
    httpServer?.once('listening', () => {
        const load: (id: '@nx/devkit') => { readonly emitReadySignal: typeof emitReadySignal } = createRequire(import.meta.url);
        load('@nx/devkit').emitReadySignal(httpServer);
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const readySignal = (): Plugin => ({ name: 'nx-ready-signal', sharedDuringBuild: true, ...(Predicate.isTruthy(env['NX_READY_SIGNAL_SOCKET']) && Predicate.isTruthy(env['NX_READY_SIGNAL_TASK']) && { configureServer: signal, configurePreviewServer: signal }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { readySignal };
