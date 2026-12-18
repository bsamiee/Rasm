import { once } from 'node:events';
import { mkdtempDisposableSync } from 'node:fs';
import { Server, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { readySignal } from '@rasm/vite/ready-signal';
import { Effect, Option, Schema, Stream } from 'effect';
import { createServer } from 'vite';
import { expect, it, vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const decodeSignal = Schema.decodeResult(Schema.fromJsonString(Schema.Struct({ message: Schema.Struct({ type: Schema.String, taskId: Schema.String, url: Schema.String }) })));

// --- [TESTS] ---------------------------------------------------------------------------

it('tells Nx the task is ready at the address the development server listens on', async () => {
    await using stack = new AsyncDisposableStack();
    const folder = stack.use(mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-ready-'))).path;
    const path = join(folder, 'ready.sock');
    const nx = stack.use(new Server());
    const { promise, resolve } = Promise.withResolvers<Socket>();
    nx.once('connection', resolve);
    nx.listen(path);
    await once(nx, 'listening');
    vi.stubEnv('NX_READY_SIGNAL_SOCKET', path);
    vi.stubEnv('NX_READY_SIGNAL_TASK', 'page:serve');
    const server = await createServer({ configFile: false, root: folder, logLevel: 'silent', plugins: [readySignal()], server: { host: '127.0.0.1', port: 0 } });
    stack.defer(() => server.close());
    await server.listen();
    const socket = stack.use(await promise);
    const signal = await Stream.fromAsyncIterable(socket.iterator({ destroyOnReturn: false }), (error) => error).pipe(
        Stream.decodeText,
        Stream.scan(
            () => '',
            (received, text: string) => received + text,
        ),
        Stream.filterMap((received) => decodeSignal(received.slice(received.indexOf(':') + 1))),
        Stream.runHead,
        Effect.runPromise,
    );

    expect(Option.getOrThrow(signal).message).toStrictEqual({ type: 'nx-ready-signal:ready', taskId: 'page:serve', url: server.resolvedUrls?.local[0] });
});
