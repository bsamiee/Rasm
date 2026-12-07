import type { Buffer } from 'node:buffer';
import { once } from 'node:events';
import { mkdtempDisposableSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { Server } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { readySignal } from '@rasm/vite/ready-signal';
import { Record, Schema } from 'effect';
import { build, createLogger, createServer, type Plugin, type Rolldown } from 'vite';
import { describe, expect, it, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCAL_ENTRY = join(import.meta.dirname, '__checks-entry__.js');
const LOCAL_PEER = join(import.meta.dirname, '__checks-peer__.js');
const VENDOR_ENTRY = join(import.meta.dirname, 'node_modules', '__vendor__', 'entry.js');
const VENDOR_PEER = join(import.meta.dirname, 'node_modules', '__vendor__', 'peer.js');

// --- [MODELS] --------------------------------------------------------------------------

const json = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const built = ({ modules, options, plugins = [], sourcemap = false }: { readonly modules: Record.ReadonlyRecord<string, string>; readonly options: Rolldown.InputOptions & { readonly output: Rolldown.OutputOptions }; readonly plugins?: readonly Plugin[]; readonly sourcemap?: boolean | 'hidden' }) => {
    const logged: (string | undefined)[] = [];
    const sources: Plugin = {
        name: 'sources',
        enforce: 'pre',
        resolveId: (id) => (Record.has(modules, id) ? id : undefined),
        load: (id) => modules[id],
    };
    const seen: Plugin = {
        name: 'seen',
        onLog(level, log) {
            if (level === 'warn') {
                logged.push(log.code);
            }
        },
    };
    const result = build({ configFile: false, root: import.meta.dirname, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [sources, ...plugins, seen], build: { write: false, sourcemap, rolldownOptions: { input: Record.keys(modules).slice(0, 1), ...options } } });
    return { result, logged };
};

const firstChunk = (output: Awaited<ReturnType<typeof build>>) => ('output' in output ? output.output[0] : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('rolldown warnings the checks refuse', () => {
    it.for<{ readonly code: string; readonly options: Parameters<typeof built>[0]['options']; readonly modules: Record.ReadonlyRecord<string, string> }>([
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
        const plain = built({ modules, options });

        await expect(plain.result).resolves.toBeDefined();
        expect(plain.logged).toContain(code);
        await expect(built({ modules, options, plugins: [checks()] }).result).rejects.toMatchObject({ errors: [{ code }] });
    });

    it('refuses direct eval in local modules while silencing eval inside node_modules', async () => {
        const local = built({ modules: { [LOCAL_ENTRY]: "console.log(eval('1'));\n" }, options: { output: { format: 'es' } }, plugins: [checks()] });
        const vendor = built({ modules: { [VENDOR_ENTRY]: "console.log(eval('1'));\n" }, options: { output: { format: 'es' } }, plugins: [checks()] });

        await expect(local.result).rejects.toMatchObject({ errors: [{ code: 'EVAL' }] });
        await expect(vendor.result).resolves.toMatchObject({ output: [{ type: 'chunk' }] });
        expect(vendor.logged).not.toContain('EVAL');
    });

    it('refuses circular dependencies among local modules while silencing cycles inside node_modules', async () => {
        const local = {
            [LOCAL_ENTRY]: `import { peer } from ${json(LOCAL_PEER)};\nexport const head = 1;\nconsole.log(peer);\n`,
            [LOCAL_PEER]: `import { head } from ${json(LOCAL_ENTRY)};\nexport const peer = head + 1;\n`,
        };
        const vendor = built({
            modules: {
                [VENDOR_ENTRY]: `import { peer } from ${json(VENDOR_PEER)};\nexport const head = 1;\nconsole.log(peer);\n`,
                [VENDOR_PEER]: `import { head } from ${json(VENDOR_ENTRY)};\nexport const peer = head + 1;\n`,
            },
            options: { output: { format: 'es' } },
            plugins: [checks()],
        });

        await expect(built({ modules: local, options: { output: { format: 'es' } }, plugins: [checks()] }).result).rejects.toMatchObject({ errors: [{ code: 'CIRCULAR_DEPENDENCY' }] });
        await expect(vendor.result).resolves.toMatchObject({ output: [{ type: 'chunk' }] });
        expect(vendor.logged).not.toContain('CIRCULAR_DEPENDENCY');
    });

    it('refuses hidden sourcemaps and strips embedded sources when sourcemaps are enabled', async () => {
        const plugin = checks();
        const emitted = await built({ modules: { [LOCAL_ENTRY]: 'export const value = 1;\n' }, options: { output: { format: 'es' } }, plugins: [checks()], sourcemap: true }).result;

        expect(plugin.sharedDuringBuild).toBe(true);
        await expect(built({ modules: { [LOCAL_ENTRY]: 'export const value = 1;\n' }, options: { output: { format: 'es' } }, plugins: [plugin], sourcemap: 'hidden' }).result).rejects.toThrow(/unsupported sourcemap hidden/u);
        await expect(built({ modules: { [LOCAL_ENTRY]: 'export const value = 1;\n' }, options: { output: { format: 'es', sourcemap: 'hidden' } }, plugins: [plugin] }).result).rejects.toThrow(/unsupported sourcemap hidden/u);
        expect(firstChunk(emitted)?.map?.sourcesContent).toBeUndefined();
    });

    it('resolves package subpath imports with query strings ahead of wildcard #/* patterns', async () => {
        using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-checks-'));
        await Promise.all([
            writeFile(join(folder.path, 'package.json'), json({ type: 'module', imports: { '#/*': './*.ts', '#/*.css': './*.css' } })),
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
