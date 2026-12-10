import { dirname, join, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { ExtensionError } from '@rasm/web-extension/errors';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Effect, ErrorReporter, FileSystem, Option, Record, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import { build, mergeConfig, resolveConfig } from 'vite';
import { assert, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = { manifest_version: 3, name: 'Fixture Extension', version: '1.0.0', minimum_chrome_version: '144' } as const;
const PAGES = ['popup.html', 'options.html', 'settings.html', 'panel.html', 'devtools.html', 'newtab.html', 'sandbox.html', 'help.html'] as const;
const PAGE_ENTRIES = {
    background: { service_worker: 'scripts/worker.js', type: 'module' },
    action: { default_popup: '/popup.html' },
    options_page: 'options.html',
    options_ui: { page: 'settings.html' },
    side_panel: { default_path: 'panel.html' },
    devtools_page: 'devtools.html',
    chrome_url_overrides: { newtab: 'newtab.html' },
    sandbox: { pages: ['sandbox.html'] },
    web_accessible_resources: [{ resources: ['help.html', './help.html', 'icons/*', 'guide.txt'], matches: ['https://example.test/*'] }],
} as const;
const MESSAGES = { title: { message: 'Drawing tools' } };

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const WorkerOutput = Schema.fromJsonString(Schema.Tuple([Schema.String, Schema.Finite]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepare = Effect.fnUntraced(function* (manifest: unknown, files: Readonly<Record<string, string>> = {}) {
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

const config = (root: string) => mergeConfig(chromeExtension(), { configFile: false, root, logLevel: 'silent', build: { outDir: 'out' } });

// --- [COMPOSITION] ---------------------------------------------------------------------

it('discovers normalized, distinct entrypoints for every supported MV3 page role and the module worker, but not ordinary resources', () =>
    Effect.gen(function* () {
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
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('distinguishes missing and ordinary manifests from an MV3 extension with no entrypoints', () =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const [missing, ordinary, extension] = yield* Effect.all([fs.makeTempDirectoryScoped(), prepare({ name: 'Website' }), prepare(MANIFEST)]);
        const entries = yield* Effect.forEach([missing, ordinary, extension], chromeExtension.entries);
        assert.deepStrictEqual(entries, [Option.none(), Option.none(), Option.some([])]);
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('rejects the MV2 manifest instead of treating it as an extension-less website', () =>
    Effect.gen(function* () {
        const root = yield* prepare({ ...MANIFEST, manifest_version: 2 });
        const failure = yield* Effect.flip(chromeExtension.entries(root));
        assert.instanceOf(failure, Schema.SchemaError);
        assert.include(failure.message, 'manifest_version');
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('identifies a declared entry whose source is missing', () =>
    Effect.gen(function* () {
        const root = yield* prepare({ ...MANIFEST, action: { default_popup: 'missing.html' } });
        const failure = yield* Effect.flip(chromeExtension.entries(root));
        assert.instanceOf(failure, ExtensionError);
        assert.deepInclude(failure, { reason: { _tag: 'Unavailable' }, subject: 'missing.html' });
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('builds a Chrome-targeted MV3 worker, popup, locale and manifest-declared icons', () =>
    Effect.gen(function* () {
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
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('bundles default and named injection functions together with their transitive dependency and preserves their results', () =>
    Effect.gen(function* () {
        const root = yield* prepare(
            { ...MANIFEST, background: { service_worker: 'worker.js', type: 'module' } },
            {
                'package.json': '{"type":"module"}',
                'worker.ts': 'import greet, { count } from "./inject.ts?injection"; console.log(JSON.stringify([greet("Ada"), count(4, 7)]));',
                'inject.ts': 'import { greeting } from "./greeting"; export default (name: string) => greeting(name); export const count = (a: number, b: number) => a + b;',
                'greeting.ts': 'export const greeting = (name: string) => `Hello, ${name}!`;',
            },
        );
        yield* Effect.promise(() => build(config(root)));
        const handle = yield* ChildProcess.make(process.execPath, [join(root, 'out', 'worker.js')]);
        const { code, stdout, stderr } = yield* Effect.all({ code: handle.exitCode, stdout: handle.stdout.pipe(Stream.decodeText, Stream.mkString), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString) }, { concurrency: 'unbounded' });
        assert.strictEqual(code, 0, stderr);
        assert.deepStrictEqual(yield* Schema.decodeEffect(WorkerOutput)(stdout), ['Hello, Ada!', 11]);
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it.each([
    { reason: { _tag: 'Unavailable' } as const, subject: 'Tab zoom', expected: { tag: 'Unavailable', severity: 'Warn', ignore: false } },
    { reason: undefined, subject: 'Read tab', expected: { tag: 'Refused', severity: 'Info', ignore: true } },
])('reports a rejected $subject operation as $expected.severity', ({ reason, subject, expected }) =>
    Effect.gen(function* () {
        const failure = yield* Effect.flip(ExtensionError.call(subject, () => Promise.reject(new Error('Tab closed')), reason));
        assert.deepStrictEqual({ tag: failure.reason._tag, severity: failure[ErrorReporter.severity], ignore: failure[ErrorReporter.ignore] }, expected);
        assert.strictEqual(failure.subject, subject);
    }).pipe(Effect.runPromise),
);
