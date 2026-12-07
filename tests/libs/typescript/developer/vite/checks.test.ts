import { once } from 'node:events';
import { mkdtempDisposableSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { createServer as createSocketServer, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { readySignal } from '@rasm/vite/ready-signal';
import { build, createLogger, createServer, type Plugin, type Rolldown } from 'vite';
import { describe, expect, it, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCAL_ENTRY = join(import.meta.dirname, '__checks-entry__.js');
const LOCAL_PEER = join(import.meta.dirname, '__checks-peer__.js');
const VENDOR_ENTRY = join(import.meta.dirname, 'node_modules', '__vendor__', 'entry.js');
const VENDOR_PEER = join(import.meta.dirname, 'node_modules', '__vendor__', 'peer.js');

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveMemoryId = (modules: Readonly<Record<string, string>>, id: string) => {
    if (!Object.hasOwn(modules, id)) {
        return;
    }
    return id.startsWith('/') ? id : `\0${id}`;
};

const built = (modules: Readonly<Record<string, string>>, options: Rolldown.InputOptions & { readonly output: Rolldown.OutputOptions }, plugins: readonly Plugin[], input = Object.keys(modules)[0] ?? 'entry', extraBuild: { readonly sourcemap?: boolean | 'hidden' } = {}) => {
    const logged: (string | undefined)[] = [];
    const sources: Plugin = {
        name: 'sources',
        enforce: 'pre',
        resolveId: (id) => resolveMemoryId(modules, id),
        load: (id) => modules[id.startsWith('\0') ? id.slice(1) : id],
    };
    const seen: Plugin = {
        name: 'seen',
        onLog(level, log) {
            if (level === 'warn') {
                logged.push(log.code);
            }
        },
    };
    const result = build({ configFile: false, root: import.meta.dirname, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [sources, ...plugins, seen], build: { write: false, ...extraBuild, rolldownOptions: { input, ...options } } });
    return { result, logged };
};

const firstChunk = (output: Awaited<ReturnType<typeof build>>) => ('output' in output ? output.output[0] : undefined);

const readSocketChunk = (socket: Socket, resolveChunk: (chunk: string) => void) => {
    socket.setEncoding('utf-8');
    socket.once('data', (chunk: string) => {
        resolveChunk(chunk);
        socket.destroy();
    });
};

const boundPort = (server: Awaited<ReturnType<typeof createServer>>): number => {
    const address = server.httpServer?.address();
    return typeof address === 'object' && address !== null ? address.port : 0;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('rolldown warnings the checks refuse', () => {
    it.for<{ readonly code: string; readonly options: Parameters<typeof built>[1]; readonly modules: Readonly<Record<string, string>> }>([
        { code: 'CANNOT_CALL_NAMESPACE', options: { output: { format: 'es' } }, modules: { entry: "import * as ns from 'a';\nconsole.log(ns());\n", a: 'export const b = 1;\n' } },
        { code: 'COMMONJS_VARIABLE_IN_ESM', options: { output: { format: 'es' } }, modules: { entry: 'export const a = 1;\nmodule.exports.b = 2;\n' } },
        { code: 'DEPRECATED_IMPORT_ASSERTION', options: { external: ['outside'], experimental: { importAttributes: true }, output: { format: 'es' } }, modules: { entry: "import data from 'outside' assert { type: 'json' };\nconsole.log(data);\n" } },
        { code: 'DUPLICATE_SHEBANG', options: { output: { format: 'es', postBanner: '#!/usr/bin/env node' } }, modules: { entry: '#!/usr/bin/env node\nconsole.log(process.argv);\n' } },
        { code: 'EMPTY_IMPORT_META', options: { output: { format: 'cjs' } }, modules: { entry: 'console.log(import.meta.url);\n' } },
        {
            code: 'FILE_NAME_CONFLICT',
            options: {
                plugins: {
                    name: 'sheets',
                    buildStart() {
                        this.emitFile({ type: 'asset', fileName: 'sheet.txt', source: 'Section A-A' });
                        this.emitFile({ type: 'asset', fileName: 'Sheet.txt', source: 'Section B-B' });
                    },
                },
                output: { format: 'es' },
            },
            modules: { entry: 'console.log(1);\n' },
        },
        { code: 'IMPORT_IS_UNDEFINED', options: { output: { format: 'es' } }, modules: { entry: "import * as ns from 'a';\nconsole.log(ns.c);\n", a: 'export const b = 1;\n' } },
        { code: 'INVALID_ANNOTATION', options: { output: { format: 'es' } }, modules: { [LOCAL_ENTRY]: '/* @__PURE__ */ const x = 1;\nconsole.log(x);\n' } },
        { code: 'INVALID_IMPORT_ATTRIBUTE', options: { external: ['outside'], experimental: { importAttributes: true }, output: { format: 'es' } }, modules: { entry: "export const load = (opts) => import('outside', opts);\n" } },
        { code: 'MISSING_GLOBAL_NAME', options: { external: ['outside'], preserveEntrySignatures: 'strict', output: { format: 'iife', name: 'bundle' } }, modules: { entry: "import value from 'outside';\nexport const shown = value;\n" } },
        { code: 'MISSING_NAME_OPTION_FOR_IIFE_EXPORT', options: { preserveEntrySignatures: 'strict', output: { format: 'iife' } }, modules: { entry: 'export const a = 1;\n' } },
        { code: 'MIXED_EXPORTS', options: { preserveEntrySignatures: 'strict', output: { format: 'cjs' } }, modules: { entry: 'export default 1;\nexport const a = 2;\n' } },
        { code: 'NAMESPACE_CONFLICT', options: { output: { format: 'es' } }, modules: { entry: "export * from 'a';\nexport * from 'b';\n", a: 'export const x = 1;\n', b: 'export const x = 2;\n' } },
        { code: 'SHIMMED_EXPORT', options: { shimMissingExports: true, output: { format: 'es' } }, modules: { entry: "import { missing } from 'a';\nconsole.log(missing);\n", a: 'export const b = 1;\n' } },
    ])('reports $code as a warning a build survives, and fails the build on it under the checks', async ({ code, options, modules }) => {
        const plain = built(modules, options, []);

        await expect(plain.result).resolves.toBeDefined();
        expect(plain.logged).toContain(code);
        await expect(built(modules, options, [checks()]).result).rejects.toMatchObject({ errors: [{ code }] });
    });

    it('refuses direct eval in local modules while silencing eval inside node_modules', async () => {
        const local = built({ [LOCAL_ENTRY]: "console.log(eval('1'));\n" }, { output: { format: 'es' } }, [checks()], LOCAL_ENTRY);
        const vendor = built({ [VENDOR_ENTRY]: "console.log(eval('1'));\n" }, { output: { format: 'es' } }, [checks()], VENDOR_ENTRY);

        await expect(local.result).rejects.toMatchObject({ errors: [{ code: 'EVAL' }] });
        await expect(vendor.result).resolves.toMatchObject({ output: [{ type: 'chunk' }] });
        expect(vendor.logged).not.toContain('EVAL');
    });

    it('refuses circular dependencies among local modules while silencing cycles inside node_modules', async () => {
        const localModules = {
            [LOCAL_ENTRY]: `import { peer } from ${JSON.stringify(LOCAL_PEER)};\nexport const head = 1;\nconsole.log(peer);\n`,
            [LOCAL_PEER]: `import { head } from ${JSON.stringify(LOCAL_ENTRY)};\nexport const peer = head + 1;\n`,
        };
        const vendorModules = {
            [VENDOR_ENTRY]: `import { peer } from ${JSON.stringify(VENDOR_PEER)};\nexport const head = 1;\nconsole.log(peer);\n`,
            [VENDOR_PEER]: `import { head } from ${JSON.stringify(VENDOR_ENTRY)};\nexport const peer = head + 1;\n`,
        };
        const vendor = built(vendorModules, { output: { format: 'es' } }, [checks()], VENDOR_ENTRY);

        await expect(built(localModules, { output: { format: 'es' } }, [checks()], LOCAL_ENTRY).result).rejects.toMatchObject({ errors: [{ code: 'CIRCULAR_DEPENDENCY' }] });
        await expect(vendor.result).resolves.toMatchObject({ output: [{ type: 'chunk' }] });
        expect(vendor.logged).not.toContain('CIRCULAR_DEPENDENCY');
    });

    it('refuses hidden sourcemaps and strips embedded sources when sourcemaps are enabled', async () => {
        const plugin = checks();
        const emitted = await built({ [LOCAL_ENTRY]: 'export const value = 1;\n' }, { output: { format: 'es' } }, [checks()], LOCAL_ENTRY, { sourcemap: true }).result;

        expect(plugin.sharedDuringBuild).toBe(true);
        await expect(built({ [LOCAL_ENTRY]: 'export const value = 1;\n' }, { output: { format: 'es' } }, [plugin], LOCAL_ENTRY, { sourcemap: 'hidden' }).result).rejects.toThrow(/build\.sourcemap hidden binds no debugger/u);
        await expect(built({ [LOCAL_ENTRY]: 'export const value = 1;\n' }, { output: { format: 'es', sourcemap: 'hidden' } }, [plugin], LOCAL_ENTRY).result).rejects.toThrow(/build\.sourcemap hidden binds no debugger/u);
        expect(firstChunk(emitted)?.map?.sourcesContent).toBeUndefined();
    });

    it('resolves package subpath imports with query strings ahead of wildcard #/* patterns', async () => {
        using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-checks-'));
        await Promise.all([
            writeFile(join(folder.path, 'package.json'), JSON.stringify({ type: 'module', imports: { '#/*': './*.ts', '#/*.css': './*.css' } })),
            writeFile(join(folder.path, 'style.css'), '.mark { color: red; }\n'),
            writeFile(join(folder.path, 'entry.ts'), "import css from '#/style.css?inline';\nconsole.log(css);\n"),
        ]);
        const output = await build({ configFile: false, root: folder.path, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [checks()], build: { write: false, rolldownOptions: { input: join(folder.path, 'entry.ts') } } });

        expect(firstChunk(output)?.code).toContain('.mark');
    });
});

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
        const ipc = createSocketServer();
        stack.defer(async () => {
            const closed = once(ipc, 'close');
            ipc.close();
            await closed;
        });
        const message = Promise.withResolvers<string>();
        ipc.once('connection', (socket) => readSocketChunk(socket, message.resolve));
        ipc.listen(socketPath);
        await once(ipc, 'listening');
        vi.stubEnv('NX_READY_SIGNAL_SOCKET', socketPath);
        vi.stubEnv('NX_READY_SIGNAL_TASK', 'demo:serve');
        const server = await createServer({ configFile: false, root: folder, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [readySignal()], server: { host: '127.0.0.1', port: 0 } });
        stack.defer(() => server.close());
        await server.listen();
        const payload = await message.promise;

        expect(payload).toContain('"type":"nx-ready-signal:ready"');
        expect(payload).toContain('"taskId":"demo:serve"');
        expect(payload).toContain(`"url":"http://127.0.0.1:${boundPort(server)}/"`);
    });
});
