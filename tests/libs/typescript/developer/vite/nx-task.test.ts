import { mkdtempDisposableSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { nxTask } from '@rasm/vite/nx-task';
import { PseudoIPCServer } from 'nx/src/tasks-runner/pseudo-ipc';
import { createServer } from 'vite';
import { expect, it, vi } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

it('tells Nx the task is ready at the address the development server listens on', async () => {
    await using stack = new AsyncDisposableStack();
    const folder = stack.use(mkdtempDisposableSync(join(tmpdir(), 'vite-'))).path;
    const path = join(folder, 'ready.sock');
    const nx = stack.adopt(new PseudoIPCServer(path), (ipc) => ipc.close());
    const { promise, resolve } = Promise.withResolvers();
    await nx.init();
    nx.onMessageFromChildren(resolve);
    const taskId = 'صفحه:serve:preview';
    vi.stubEnv('NX_READY_SIGNAL_SOCKET', path);
    vi.stubEnv('NX_READY_SIGNAL_TASK', taskId);
    const server = await createServer({ configFile: false, root: folder, logLevel: 'silent', plugins: [nxTask({ readySignal: true })], server: { host: '127.0.0.1', port: 0 } });
    stack.defer(() => server.close());
    await server.listen();

    await expect(promise).resolves.toStrictEqual({ type: 'nx-ready-signal:ready', taskId, url: server.resolvedUrls?.local[0] });
});
