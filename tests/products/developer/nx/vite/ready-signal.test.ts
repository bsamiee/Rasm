import type { Buffer } from 'node:buffer';
import { once } from 'node:events';
import { mkdtempDisposableSync } from 'node:fs';
import { Server } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { readySignal } from '@rasm/nx-vite/ready-signal';
import { createLogger, createServer } from 'vite';
import { describe, expect, it, vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readySignal, () => {
    it('starts cleanly without emitting when NX_READY_SIGNAL_SOCKET is unset', async () => {
        await using stack = new AsyncDisposableStack();
        const folder = stack.use(mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-ready-noop-'))).path;
        vi.stubEnv('NX_READY_SIGNAL_SOCKET', undefined);
        vi.stubEnv('NX_READY_SIGNAL_TASK', undefined);
        const plugin = readySignal();
        const server = await createServer({ configFile: false, root: folder, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [plugin], server: { host: '127.0.0.1', port: 0 } });
        stack.defer(() => server.close());
        await server.listen();

        expect({ sharedDuringBuild: plugin.sharedDuringBuild, listening: server.httpServer?.listening }).toStrictEqual({ sharedDuringBuild: true, listening: true });
    });

    it('emits an Nx ready signal with the bound server URL when NX_READY_SIGNAL_SOCKET and NX_READY_SIGNAL_TASK are set', async () => {
        await using stack = new AsyncDisposableStack();
        const folder = stack.use(mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-ready-'))).path;
        const socketPath = join(folder, 'ready.sock');
        const ipc = stack.use(new Server());
        const message = Promise.withResolvers<Buffer>();
        ipc.once('connection', (socket) => {
            stack.use(socket).once('data', message.resolve);
        });
        ipc.listen(socketPath);
        await once(ipc, 'listening');
        vi.stubEnv('NX_READY_SIGNAL_SOCKET', socketPath);
        vi.stubEnv('NX_READY_SIGNAL_TASK', 'demo:serve');
        const server = await createServer({ configFile: false, root: folder, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [readySignal()], server: { host: '127.0.0.1', port: 0 } });
        stack.defer(() => server.close());
        await server.listen();
        const payload = String(await message.promise);

        expect(payload).toContain('"type":"nx-ready-signal:ready"');
        expect(payload).toContain('"taskId":"demo:serve"');
        expect(payload).toContain(`"url":"${server.resolvedUrls?.local[0]}"`);
    });
});
