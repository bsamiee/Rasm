import { Buffer } from 'node:buffer';
import { once } from 'node:events';
import { mkdtempDisposableSync } from 'node:fs';
import { Server, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { readySignal } from '@rasm/vite/ready-signal';
import { Effect, Function, Option, Result, Schema, Stream } from 'effect';
import { createServer } from 'vite';
import { expect, it, vi } from 'vitest';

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
    const taskId = 'صفحه:serve:preview';
    vi.stubEnv('NX_READY_SIGNAL_TASK', taskId);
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
        Stream.filterMap((received) => {
            const frame = /^NX_MSG_(?<length>\d+):(?<body>.*)$/sv.exec(received)?.groups;
            return Result.fromNullishOr(frame?.['body'], Function.constVoid).pipe(Result.filterOrFail((body) => Buffer.byteLength(body) === Number(frame?.['length']), Function.constVoid));
        }),
        Stream.runHead,
        Effect.runPromise,
    );

    expect(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(Option.getOrThrow(signal))).toStrictEqual({ type: 'TO_PARENT_FROM_CHILDREN', message: { type: 'nx-ready-signal:ready', taskId, url: server.resolvedUrls?.local[0] } });
});
