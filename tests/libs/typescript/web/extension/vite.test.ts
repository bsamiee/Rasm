import { dirname, join, relative } from 'node:path';
import { createContext, runInContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ExtensionError } from '@rasm/web-extension/errors';
import { extensionVite } from '@rasm/web-extension/vite.node';
import { Effect, FileSystem, Option, Queue, Record, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import { build, mergeConfig, type PluginOption } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [FIXTURES] ------------------------------------------------------------------------

const MANIFEST = { manifest_version: 3, name: 'Drawing tools', version: '1.0.0' };
const WORKER_MANIFEST = { ...MANIFEST, background: { service_worker: 'worker.js', type: 'module' } };
const UNITS_MODULE: PluginOption = { name: 'units', resolveId: (id) => (id === 'virtual:units' ? '\0virtual:units' : undefined), load: (id) => (id === '\0virtual:units' ? 'export const unit = "mm";' : undefined) };

const writeExtension = Effect.fnUntraced(function* (manifest: unknown, files: Record.ReadonlyRecord<string, string> = {}) {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
    yield* Effect.forEach(
        Record.toEntries({ 'manifest.json': yield* Schema.encodeEffect(Json)(manifest), ...files }),
        ([file, text]) => {
            const path = join(root, file);
            return fs.makeDirectory(dirname(path), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(path, text)));
        },
        { discard: true },
    );
    return root;
});

const buildExtension = Effect.fnUntraced(function* (root: string, plugins: readonly PluginOption[] = []) {
    const outDir = join(root, 'unpacked');
    yield* ExtensionError.call(root, () => build(mergeConfig(extensionVite({ plugins }), { configFile: false, root, logLevel: 'silent', build: { outDir } })));
    return outDir;
});

const runWorker = Effect.fnUntraced(function* (outDir: string) {
    const worker = yield* ChildProcess.make(process.execPath, [join(outDir, 'worker.js')]);
    const { code, output } = yield* Effect.all({ code: worker.exitCode, output: worker.all.pipe(Stream.decodeText, Stream.mkString) }, { concurrency: 'unbounded' });
    assert.strictEqual(code, 0, output);
    return yield* Schema.decodeEffect(Json)(output);
}, Effect.scoped);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('extensionVite.entries', (suite) => {
    suite.effect.each([
        { role: 'module worker', declared: { background: { service_worker: 'scripts/worker.js', type: 'module' } }, source: 'scripts/worker.ts' },
        { role: 'action popup', declared: { action: { default_popup: '/page.html' } }, source: 'page.html' },
        { role: 'options page', declared: { options_page: 'page.html' }, source: 'page.html' },
        { role: 'embedded options page', declared: { options_ui: { page: 'page.html' } }, source: 'page.html' },
        { role: 'side panel', declared: { side_panel: { default_path: 'page.html' } }, source: 'page.html' },
        { role: 'developer tools page', declared: { devtools_page: 'page.html' }, source: 'page.html' },
        { role: 'new tab page', declared: { chrome_url_overrides: { newtab: 'page.html' } }, source: 'page.html' },
        { role: 'document viewer', declared: { mime_types_handler: { 'application/pdf': { handler_url: 'page.html' } } }, source: 'page.html' },
        { role: 'sandboxed page', declared: { sandbox: { pages: ['page.html'] } }, source: 'page.html' },
        { role: 'page named twice among other web resources', declared: { web_accessible_resources: [{ resources: ['page.html', './page.html', 'icons/*', 'guide.txt'], matches: ['https://drawings.test/*'] }] }, source: 'page.html' },
    ])(
        'finds the source of a $role',
        Effect.fnUntraced(function* ({ declared, source }) {
            const root = yield* writeExtension({ ...MANIFEST, ...declared }, { [source]: '', 'guide.txt': '' });
            const entries = yield* extensionVite.entries(root);
            assert.deepStrictEqual(
                Option.map(entries, (paths) => paths.map((path) => relative(root, path))),
                Option.some([source]),
            );
        }),
    );

    suite.effect(
        'tells a folder without an extension from an extension without entries',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const roots = yield* Effect.all([fs.makeTempDirectoryScoped(), writeExtension({ name: 'Website' }), writeExtension(MANIFEST)]);
            assert.deepStrictEqual(yield* Effect.forEach(roots, extensionVite.entries), [Option.none(), Option.none(), Option.some([])]);
        }),
    );

    suite.effect.each([
        { refused: 'Manifest V2', manifest: { ...MANIFEST, manifest_version: 2 } },
        { refused: 'an unknown message serialization', manifest: { ...MANIFEST, message_serialization: 'cbor' } },
    ])(
        'refuses $refused',
        Effect.fnUntraced(function* ({ manifest }) {
            const root = yield* writeExtension(manifest);
            assert.instanceOf(yield* Effect.flip(extensionVite.entries(root)), Schema.SchemaError);
        }),
    );

    suite.effect(
        'names a declared page whose source is missing',
        Effect.fnUntraced(function* () {
            const root = yield* writeExtension({ ...MANIFEST, options_page: 'missing.html' });
            assert.deepInclude(yield* Effect.flip(extensionVite.entries(root)), { _tag: 'ExtensionError', reason: { _tag: 'Unavailable' }, subject: 'missing.html' });
        }),
    );
});

it.layer(layer, { excludeTestServices: true })('extensionVite', (suite) => {
    suite.effect(
        'writes the manifest, its messages, and its entries where the manifest declares them',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const manifest = { ...WORKER_MANIFEST, default_locale: 'en', action: { default_popup: 'popup.html' } };
            const messages = { title: { message: 'Drawing tools' } };
            const root = yield* writeExtension(manifest, { 'worker.ts': 'console.log(JSON.stringify("started"));', 'popup.html': '<!doctype html><title>Choose a drawing</title>', '_locales/en/messages.json': yield* Schema.encodeEffect(Json)(messages) });
            const outDir = yield* buildExtension(root);
            const written = yield* Effect.forEach(['manifest.json', '_locales/en/messages.json'], (path) => Effect.flatMap(fs.readFileString(join(outDir, path)), Schema.decodeEffect(Json)));
            assert.deepStrictEqual(written, [manifest, messages]);
            assert.strictEqual(yield* runWorker(outDir), 'started');
            assert.include(yield* fs.readFileString(join(outDir, 'popup.html')), '<title>Choose a drawing</title>');
        }),
    );

    suite.effect(
        'draws each declared icon as a PNG of its size',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* writeExtension(
                { ...WORKER_MANIFEST, action: { default_icon: { 32: 'icons/action.png' } }, icons: { 16: 'icons/small.png', 128: 'icons/store.png' } },
                { 'worker.ts': '', 'package.json': yield* Schema.encodeEffect(Json)({ config: { brand: '#2458a4' } }), 'icons/mark.svg': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path fill="currentColor" d="M4 4h16v16H4z"/></svg>' },
            );
            const outDir = yield* buildExtension(root);
            const drawn = yield* Effect.forEach(['icons/small.png', 'icons/action.png', 'icons/store.png'], (path) =>
                Effect.map(fs.readFile(join(outDir, path)), (bytes) => {
                    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
                    return { signature: view.getBigUint64(0), width: view.getUint32(16), height: view.getUint32(20) };
                }),
            );
            assert.deepStrictEqual(
                drawn,
                [16, 32, 128].map((size) => ({ signature: 0x89_50_4e_47_0d_0a_1a_0an, width: size, height: size })),
            );
        }),
    );

    suite.effect.each([
        { version: '84', kept: false },
        { version: '85', kept: true },
    ])(
        'keeps logical assignment, new in Chrome 85, for minimum Chrome $version: $kept',
        Effect.fnUntraced(function* ({ version, kept }) {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* writeExtension({ ...WORKER_MANIFEST, minimum_chrome_version: version }, { 'worker.ts': 'globalThis.name ||= "untitled";' });
            const worker = yield* Effect.flatMap(buildExtension(root), (outDir) => fs.readFileString(join(outDir, 'worker.js')));
            assert.strictEqual(worker.includes('||='), kept);
        }),
    );

    suite.effect(
        'imports each export of a module as a function that needs nothing outside itself',
        Effect.fnUntraced(function* () {
            const root = yield* writeExtension(WORKER_MANIFEST, {
                'worker.ts': 'import label, { area } from "./label.ts?function"; console.log(JSON.stringify([label, area].map((run) => (0, eval)(`(${run})`)(4, 7))));',
                'label.ts': 'import { unit } from "virtual:units"; import { join } from "./join"; export default (width: number, height: number) => join(width, height) + unit; export const area = (width: number, height: number) => width * height;',
                'join.ts': 'export const join = (width: number, height: number) => `${width} x ${height} `;',
            });
            assert.deepStrictEqual(yield* Effect.flatMap(buildExtension(root, [UNITS_MODULE]), runWorker), ['4 x 7 mm', 28]);
        }),
    );

    suite.effect(
        'writes each script as a classic script a page can run again, sharing no declaration with it',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* writeExtension(WORKER_MANIFEST, {
                'worker.ts': 'import { path as ruler } from "./ruler.ts?script"; import { path as nested } from "./grid/ruler.ts?script"; console.log(JSON.stringify([ruler, nested]));',
                'ruler.ts': 'import { unit } from "virtual:units"; export const label = unit; globalThis.drawn.push(label);',
                'grid/ruler.ts': 'const label = "grid"; globalThis.drawn.push(label);',
            });
            const outDir = yield* buildExtension(root, [UNITS_MODULE]);
            const paths = yield* Effect.flatMap(runWorker(outDir), Schema.decodeUnknownEffect(Schema.Tuple([Schema.String, Schema.String])));
            const scripts = yield* Effect.forEach(paths, (path) => fs.readFileString(join(outDir, path)));
            const page = createContext({ drawn: [] });
            [...scripts, ...scripts].forEach((script) => {
                runInContext(script, page);
            });
            assert.deepStrictEqual({ ...page }, { drawn: ['mm', 'grid', 'mm', 'grid'] });
        }),
    );

    suite.effect(
        'writes scripts of one name from two folders apart, one of them outside its root',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const parent = yield* writeExtension(MANIFEST, {
                'ruler.ts': 'globalThis.drawn.push("outside");',
                'extension/manifest.json': yield* Schema.encodeEffect(Json)(WORKER_MANIFEST),
                'extension/worker.ts': 'import { path as outside } from "../ruler.ts?script"; import { path as inside } from "./ruler.tsx?script"; console.log(JSON.stringify([outside, inside]));',
                'extension/ruler.tsx': 'globalThis.drawn.push("inside");',
            });
            const outDir = yield* buildExtension(join(parent, 'extension'));
            const paths = yield* Effect.flatMap(runWorker(outDir), Schema.decodeUnknownEffect(Schema.Array(Schema.String)));
            const page = createContext({ drawn: [] });
            const scripts = yield* Effect.forEach(paths, (path) => fs.readFileString(join(outDir, path)));
            scripts.forEach((script) => {
                runInContext(script, page);
            });
            assert.deepStrictEqual({ ...page }, { drawn: ['outside', 'inside'] });
        }),
    );

    suite.effect(
        'writes a script again when a watched build runs for an edit elsewhere',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const source = (greeting: string) => `import { path } from "./ruler.ts?script"; console.log(JSON.stringify(["${greeting}", path]));`;
            const root = yield* writeExtension(WORKER_MANIFEST, { 'worker.ts': source('first'), 'ruler.ts': 'globalThis.drawn.push("ruler");' });
            const outDir = join(root, 'unpacked');
            const built = yield* Queue.unbounded<string>();
            const watcher = yield* Effect.acquireRelease(
                Effect.promise(() => build(mergeConfig(extensionVite(), { configFile: false, root, logLevel: 'silent', build: { outDir, watch: {} } }))),
                (held) => Effect.promise(async () => ('close' in held ? held.close() : undefined)),
            );
            ('on' in watcher ? watcher : undefined)?.on('event', ({ code }) => {
                Queue.offerAllUnsafe(
                    built,
                    ['END', 'ERROR'].filter((ended) => ended === code),
                );
            });
            assert.strictEqual(yield* Queue.take(built), 'END');
            yield* fs.remove(outDir, { recursive: true });
            yield* fs.writeFileString(join(root, 'worker.ts'), source('second'));
            assert.strictEqual(yield* Queue.take(built), 'END');
            const [greeting, path] = yield* Effect.flatMap(runWorker(outDir), Schema.decodeUnknownEffect(Schema.Tuple([Schema.String, Schema.String])));
            const page = createContext({ drawn: [] });
            runInContext(yield* fs.readFileString(join(outDir, path)), page);
            assert.deepStrictEqual([greeting, { ...page }], ['second', { drawn: ['ruler'] }]);
        }, Effect.scoped),
    );
});
