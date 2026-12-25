import { createRequire } from 'node:module';
import type { emitReadySignal, TargetConfiguration } from '@nx/devkit';
import type { Plugin, PreviewServer, ViteDevServer } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const signal = ({ httpServer }: ViteDevServer | PreviewServer): void => {
    httpServer?.once('listening', () => {
        const load: (id: '@nx/devkit') => { readonly emitReadySignal: typeof emitReadySignal } = createRequire(import.meta.url);
        load('@nx/devkit').emitReadySignal(httpServer);
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const nxTask = ({ inputs = [], outputs = [], readySignal = false }: { readonly inputs?: readonly NonNullable<TargetConfiguration['inputs']>[number][] | undefined; readonly outputs?: readonly string[] | undefined; readonly readySignal?: boolean | undefined }): Plugin => ({
    name: '@rasm/vite/nx-task',
    api: { nx: { inputs, outputs, readySignal } },
    ...(readySignal && { configureServer: signal, configurePreviewServer: signal }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { nxTask };
