import { dirname, join, relative } from 'node:path';
import { createContext, runInContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ExtensionError } from '@rasm/web-extension/errors';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Effect, FileSystem, Option, Record, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import { build, mergeConfig, type PluginOption, resolveConfig } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = { manifest_version: 3, name: 'Fixture Extension', version: '1.0.0', minimum_chrome_version: '144' } as const;
const PAGES = ['popup.html', 'options.html', 'settings.html', 'panel.html', 'devtools.html', 'newtab.html', 'sandbox.html', 'help.html', 'viewer.html'] as const;
const PAGE_ENTRIES = {
    message_serialization: 'structured_clone',
    background: { service_worker: 'scripts/worker.js', type: 'module' },
    action: { default_popup: '/popup.html' },
    options_page: 'options.html',
    options_ui: { page: 'settings.html' },
    side_panel: { default_path: 'panel.html' },
    devtools_page: 'devtools.html',
    chrome_url_overrides: { newtab: 'newtab.html' },
    mime_types_handler: { 'application/pdf': { handler_url: 'viewer.html' } },
    sandbox: { pages: ['sandbox.html'] },
    web_accessible_resources: [{ resources: ['help.html', './help.html', 'icons/*', 'guide.txt'], matches: ['https://example.test/*'] }],
} as const;
const MESSAGES = { title: { message: 'Drawing tools' } };
const VIRTUAL_TOKEN: PluginOption = {
    name: 'fixture:virtual-token',
    resolveId: (id) => (id === 'virtual:token' ? '\0virtual:token' : undefined),
    load: (id) => (id === '\0virtual:token' ? 'export const token = "forwarded";' : undefined),
};

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const WorkerOutput = Schema.fromJsonString(Schema.Tuple([Schema.String, Schema.Finite, Schema.String]));
const ScriptPaths = Schema.fromJsonString(Schema.Tuple([Schema.String, Schema.String, Schema.String, Schema.String]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepare = Effect.fnUntraced(function* (manifest: unknown, files: Record.ReadonlyRecord<string, string> = {}) {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-web-extension-' });
    yield* Effect.forEach(
        Record.toEntries({ 'manifest.json': yield* Schema.encodeEffect(Json)(manifest), ...files }),
        ([file, text]) => {
            const path = join(root, file);
            return fs.makeDirectory(dirname(path), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(path, text)));
        },
        { discard: true },
    );
    return yield* fs.realPath(root);
});

const config = (root: string, options?: { readonly plugins?: readonly PluginOption[] }) => mergeConfig(chromeExtension(options), { configFile: false, root, logLevel: 'silent', build: { outDir: 'out' } });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, buildPerTest: true })('Chrome extension build', (suite) => {
    suite.effect(
        'discovers normalized, distinct entrypoints for every supported MV3 page role and the module worker, but not ordinary resources',
        Effect.fnUntraced(function* () {
            const root = yield* prepare(
                { ...MANIFEST, ...PAGE_ENTRIES },
                {
                    'scripts/worker.ts': 'export {};',
                    ...Record.fromEntries(PAGES.map((name) => [name, `<!doctype html><title>${name}</title>`])),
                    'guide.txt': 'Help',
                },
            );
            const entries = yield* chromeExtension.entries(root);
            assert.deepStrictEqual(
                Option.map(entries, (paths) => paths.map((path) => relative(root, path)).toSorted()),
                Option.some([...PAGES, 'scripts/worker.ts'].toSorted()),
            );
        }),
    );

    suite.effect(
        'distinguishes missing and ordinary manifests from an MV3 extension with no entrypoints',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const [missing, ordinary, extension] = yield* Effect.all([fs.makeTempDirectoryScoped(), prepare({ name: 'Website' }), prepare(MANIFEST)]);
            const entries = yield* Effect.forEach([missing, ordinary, extension], chromeExtension.entries);
            assert.deepStrictEqual(entries, [Option.none(), Option.none(), Option.some([])]);
        }),
    );

    suite.effect(
        'rejects the MV2 manifest instead of treating it as an extension-less website',
        Effect.fnUntraced(function* () {
            const root = yield* prepare({ ...MANIFEST, manifest_version: 2 });
            const failure = yield* Effect.flip(chromeExtension.entries(root));
            assert.instanceOf(failure, Schema.SchemaError);
            assert.include(failure.message, 'manifest_version');
        }),
    );

    suite.effect(
        'rejects an unknown message_serialization value',
        Effect.fnUntraced(function* () {
            const root = yield* prepare({ ...MANIFEST, message_serialization: 'cbor' });
            const failure = yield* Effect.flip(chromeExtension.entries(root));
            assert.instanceOf(failure, Schema.SchemaError);
            assert.include(failure.message, 'message_serialization');
        }),
    );

    suite.effect(
        'identifies a declared entry whose source is missing',
        Effect.fnUntraced(function* () {
            const root = yield* prepare({ ...MANIFEST, action: { default_popup: 'missing.html' } });
            const failure = yield* Effect.flip(chromeExtension.entries(root));
            assert.instanceOf(failure, ExtensionError);
            assert.deepInclude(failure, { reason: { _tag: 'Unavailable' }, subject: 'missing.html' });
        }),
    );

    suite.effect(
        'builds a Chrome-targeted MV3 worker, popup, locale and manifest-declared icons',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const manifest = {
                ...MANIFEST,
                default_locale: 'en',
                background: { service_worker: 'scripts/worker.js', type: 'module' },
                action: { default_popup: 'popup.html', default_icon: { 32: 'icons/action.png' } },
                icons: { 16: 'icons/small.png', 128: 'icons/store.png' },
            };
            const root = yield* prepare(manifest, {
                'package.json': yield* Schema.encodeEffect(Json)({ type: 'module', config: { brand: '#2458a4' } }),
                'scripts/worker.ts': 'console.log("worker started");',
                'popup.html': '<!doctype html><title>Drawing tools</title><main>Choose a drawing</main>',
                '_locales/en/messages.json': yield* Schema.encodeEffect(Json)(MESSAGES),
                'icons/mark.svg': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path fill="currentColor" d="M4 4h16v16H4z"/></svg>',
            });
            const options = config(root);
            const resolved = yield* Effect.promise(() => resolveConfig(options, 'build'));
            assert.strictEqual(resolved.build.target, 'chrome144');
            yield* Effect.promise(() => build(options));
            const output = join(root, 'out');
            const [written, locale, popup, worker, pngs] = yield* Effect.all([
                fs.readFileString(join(output, 'manifest.json')).pipe(Effect.flatMap(Schema.decodeEffect(Json))),
                fs.readFileString(join(output, '_locales/en/messages.json')).pipe(Effect.flatMap(Schema.decodeEffect(Json))),
                fs.readFileString(join(output, 'popup.html')),
                fs.readFileString(join(output, manifest.background.service_worker)),
                Effect.forEach(['icons/small.png', 'icons/action.png', 'icons/store.png'], (file) => fs.readFile(join(output, file))),
            ]);
            assert.deepStrictEqual(written, manifest);
            assert.deepStrictEqual(locale, MESSAGES);
            assert.include(popup, 'Choose a drawing');
            assert.include(worker, 'worker started');
            assert.deepStrictEqual(
                pngs.map((bytes) => {
                    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
                    return { signature: [...bytes.subarray(0, 8)], width: view.getUint32(16), height: view.getUint32(20) };
                }),
                [16, 32, 128].map((width) => ({ signature: [137, 80, 78, 71, 13, 10, 26, 10], width, height: width })),
            );
        }),
    );

    suite.effect(
        'bundles default and named injection functions with transitive dependencies and forwarded plugins',
        Effect.fnUntraced(function* () {
            const root = yield* prepare(
                { ...MANIFEST, background: { service_worker: 'worker.js', type: 'module' } },
                {
                    'package.json': '{"type":"module"}',
                    'worker.ts': 'import greet, { count, forwarded } from "./inject.ts?injection"; console.log(JSON.stringify([greet("Ada"), count(4, 7), forwarded()]));',
                    'inject.ts': 'import { token } from "virtual:token"; import { greeting } from "./greeting"; export default (name: string) => greeting(name); export const count = (a: number, b: number) => a + b; export const forwarded = () => token;',
                    'greeting.ts': 'export const greeting = (name: string) => `Hello, ${name}!`;',
                },
            );
            yield* Effect.promise(() => build(config(root, { plugins: [VIRTUAL_TOKEN] })));
            const handle = yield* ChildProcess.make(process.execPath, [join(root, 'out', 'worker.js')]);
            const { code, stdout, stderr } = yield* Effect.all({ code: handle.exitCode, stdout: handle.stdout.pipe(Stream.decodeText, Stream.mkString), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString) }, { concurrency: 'unbounded' });
            assert.strictEqual(code, 0, stderr);
            assert.deepStrictEqual(yield* Schema.decodeEffect(WorkerOutput)(stdout), ['Hello, Ada!', 11, 'forwarded']);
        }),
    );

    suite.effect(
        'emits classic IIFE ?script assets for root and nested entries, forwards plugins, stays re-injection safe, and leaks no globals',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* prepare(
                { ...MANIFEST, background: { service_worker: 'worker.js', type: 'module' } },
                {
                    'package.json': '{"type":"module"}',
                    'worker.ts': 'import { token } from "virtual:token"; import * as rootScript from "./root.ts?script"; import * as first from "./a/host.ts?script"; import * as second from "./b/host.ts?script"; console.log(JSON.stringify([token, rootScript.path, first.path, second.path]));',
                    'root.ts': 'export const exportedValue = "no-leak"; globalThis.last = "root";',
                    'a/host.ts': 'import { token } from "virtual:token"; export const helper = token; const label = `a:${token}`; globalThis.runs = (globalThis.runs ?? 0) + 1; globalThis.last = label;',
                    'b/host.ts': 'const label = "b"; globalThis.last = label;',
                },
            );
            yield* Effect.promise(() => build(config(root, { plugins: [VIRTUAL_TOKEN] })));
            const handle = yield* ChildProcess.make(process.execPath, [join(root, 'out', 'worker.js')]);
            const { code, stdout, stderr } = yield* Effect.all({ code: handle.exitCode, stdout: handle.stdout.pipe(Stream.decodeText, Stream.mkString), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString) }, { concurrency: 'unbounded' });
            assert.strictEqual(code, 0, stderr);
            assert.deepStrictEqual(yield* Schema.decodeEffect(ScriptPaths)(stdout), ['forwarded', 'scripts/root.js', 'scripts/a/host.js', 'scripts/b/host.js']);
            const [rootCode, firstCode, secondCode] = yield* Effect.all([fs.readFileString(join(root, 'out', 'scripts/root.js')), fs.readFileString(join(root, 'out', 'scripts/a/host.js')), fs.readFileString(join(root, 'out', 'scripts/b/host.js'))], { concurrency: 'unbounded' });
            const sandbox: { runs: number; last: string; script?: unknown; exportedValue?: unknown; helper?: unknown } = { runs: 0, last: '' };
            const vmContext = createContext(sandbox);
            runInContext(rootCode, vmContext);
            assert.deepStrictEqual({ last: sandbox.last, script: sandbox.script, exportedValue: sandbox.exportedValue }, { last: 'root', script: undefined, exportedValue: undefined });
            runInContext(firstCode, vmContext);
            runInContext(firstCode, vmContext);
            assert.deepStrictEqual({ runs: sandbox.runs, last: sandbox.last, script: sandbox.script, helper: sandbox.helper }, { runs: 2, last: 'a:forwarded', script: undefined, helper: undefined });
            runInContext(secondCode, vmContext);
            assert.strictEqual(sandbox.last, 'b');
        }),
    );

    suite.effect(
        'rejects ?script entries outside the extension root and colliding ?script outputs',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const parent = yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-web-extension-parent-' });
            const outside = join(parent, 'outside.ts');
            yield* fs.writeFileString(outside, 'globalThis.escaped = true;');
            const outsideRoot = join(parent, 'ext');
            yield* fs.makeDirectory(outsideRoot, { recursive: true });
            yield* fs.writeFileString(join(outsideRoot, 'manifest.json'), yield* Schema.encodeEffect(Json)({ ...MANIFEST, background: { service_worker: 'worker.js', type: 'module' } }));
            yield* fs.writeFileString(join(outsideRoot, 'worker.ts'), 'import * as escaped from "../outside.ts?script"; console.log(escaped.path);');
            const outsideFailure = yield* Effect.flip(ExtensionError.call(outsideRoot, () => build(config(outsideRoot))));
            assert.instanceOf(outsideFailure.cause, Error);
            assert.include(outsideFailure.cause.message, 'must be inside root');

            const collisionRoot = yield* prepare(
                { ...MANIFEST, background: { service_worker: 'worker.js', type: 'module' } },
                {
                    'worker.ts': 'import * as tsFile from "./dup/host.ts?script"; import * as tsxFile from "./dup/host.tsx?script"; console.log(tsFile.path, tsxFile.path);',
                    'dup/host.ts': 'globalThis.a = 1;',
                    'dup/host.tsx': 'globalThis.b = 2;',
                },
            );
            const collisionFailure = yield* Effect.flip(ExtensionError.call(collisionRoot, () => build(config(collisionRoot))));
            assert.instanceOf(collisionFailure.cause, Error);
            assert.include(collisionFailure.cause.message, 'collision');
        }),
    );
});

it.effect(
    'reports a rejected operation that states no reason as Refused',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(ExtensionError.call('Read tab', () => Promise.reject(new Error('Tab closed'))));
        assert.deepStrictEqual({ tag: failure.reason._tag, subject: failure.subject }, { tag: 'Refused', subject: 'Read tab' });
    }),
);
