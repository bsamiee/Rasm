import { dirname, join, relative } from 'node:path';
import { createContext, runInContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ExtensionError } from '@rasm/web-extension/errors';
import { extensionVite } from '@rasm/web-extension/vite.node';
import { Effect, FileSystem, Option, Queue, Record, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import sharp from 'sharp';
import { build, type PluginOption, type UserConfig } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [FIXTURES] ------------------------------------------------------------------------

const FULL_BLEED = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect width="24" height="24" fill="currentColor"/></svg>';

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

const buildExtension = Effect.fnUntraced(function* (root: string, config: UserConfig = {}, options: Parameters<typeof extensionVite>[0] = {}) {
    const outDir = join(root, 'unpacked');
    yield* ExtensionError.call(root, () => build({ ...config, configFile: false, root, logLevel: 'silent', build: { ...config.build, outDir }, plugins: [extensionVite(options)] }));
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
        { role: 'module worker', declared: { background: { service_worker: 'scripts/worker.js', type: 'module' } }, sources: ['scripts/worker.ts'] },
        { role: 'action popup', declared: { action: { default_popup: '/page.html' } }, sources: ['page.html'] },
        { role: 'options page', declared: { options_page: 'page.html' }, sources: ['page.html'] },
        { role: 'embedded options page', declared: { options_ui: { page: 'page.html' } }, sources: ['page.html'] },
        { role: 'side panel', declared: { side_panel: { default_path: 'page.html' } }, sources: ['page.html'] },
        { role: 'developer tools page', declared: { devtools_page: 'page.html' }, sources: ['page.html'] },
        { role: 'new tab page', declared: { chrome_url_overrides: { newtab: 'page.html' } }, sources: ['page.html'] },
        { role: 'document viewer', declared: { mime_types_handler: { 'application/pdf': { handler_url: 'page.html' } } }, sources: ['page.html'] },
        { role: 'sandboxed page', declared: { sandbox: { pages: ['page.html'] } }, sources: ['page.html'] },
        { role: 'content script', declared: { content_scripts: [{ matches: ['https://drawings.test/*'], js: ['content.js'], css: ['content.css'] }] }, sources: ['content.ts', 'content.css'] },
        { role: 'page named twice among other web resources', declared: { web_accessible_resources: [{ resources: ['page.html', './page.html', 'icons/*', 'guide.txt'], matches: ['https://drawings.test/*'] }] }, sources: ['page.html', 'guide.txt'] },
    ] satisfies readonly { readonly role: string; readonly declared: Partial<chrome.runtime.ManifestV3>; readonly sources: readonly string[] }[])(
        'finds the source of a $role',
        Effect.fnUntraced(function* ({ declared, sources }) {
            const root = yield* writeExtension(
                { ...MANIFEST, ...declared },
                Record.fromIterableWith(sources, (source) => [source, '']),
            );
            const entries = yield* extensionVite.entries(root);
            assert.deepStrictEqual(
                Option.map(entries, (paths) => paths.map((path) => relative(root, path))),
                Option.some(sources),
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

    suite.effect(
        'refuses Manifest V2',
        Effect.fnUntraced(function* () {
            const root = yield* writeExtension({ ...MANIFEST, manifest_version: 2 });
            assert.instanceOf(yield* Effect.flip(extensionVite.entries(root)), Schema.SchemaError);
        }),
    );

    suite.effect.each([
        { kind: 'page', declared: { options_page: 'missing.html' }, missing: 'missing.html' },
        { kind: 'style sheet', declared: { content_scripts: [{ matches: ['https://drawings.test/*'], css: ['missing.css'] }] }, missing: 'missing.css' },
    ])(
        'names a declared $kind whose source is missing',
        Effect.fnUntraced(function* ({ declared, missing }) {
            const root = yield* writeExtension({ ...MANIFEST, ...declared });
            assert.deepInclude(yield* Effect.flip(extensionVite.entries(root)), { _tag: 'ExtensionError', reason: { _tag: 'Unavailable' }, subject: missing });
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
            const files = yield* Effect.forEach(['manifest.json', '_locales/en/messages.json'], (path) => Effect.flatMap(fs.readFileString(join(outDir, path)), Schema.decodeEffect(Json)));
            assert.deepStrictEqual(files, [manifest, messages]);
            assert.strictEqual(yield* runWorker(outDir), 'started');
            assert.include(yield* fs.readFileString(join(outDir, 'popup.html')), '<title>Choose a drawing</title>');
        }),
    );

    suite.effect.each([
        {
            request: 'each at its size, one two keys share at its largest',
            action: { 32: 'icons/shared.png' },
            icons: { 16: 'icons/small.png', 48: 'icons/shared.png' },
            images: [
                { path: 'icons/small.png', size: 16, artwork: 16 },
                { path: 'icons/shared.png', size: 48, artwork: 48 },
            ],
        },
        { request: 'one stated without a size at 512 pixels, by whole steps of its grid', action: 'icons/action.png', icons: {}, images: [{ path: 'icons/action.png', size: 512, artwork: 21 * 24 }] },
        { request: 'that of the store with 96 pixels of artwork in 128', action: {}, icons: { 128: 'icons/store.png' }, images: [{ path: 'icons/store.png', size: 128, artwork: 96 }] },
    ])(
        'draws the icons a manifest declares, $request',
        Effect.fnUntraced(function* ({ action, icons, images }) {
            const root = yield* writeExtension({ ...WORKER_MANIFEST, action: { default_icon: action }, icons }, { 'worker.ts': '', 'package.json': yield* Schema.encodeEffect(Json)({ config: { brand: '#2458a4' } }), 'icons/mark.svg': FULL_BLEED });
            const outDir = yield* buildExtension(root);
            const measured = yield* Effect.forEach(images, ({ path }) =>
                Effect.promise(async () => {
                    const file = join(outDir, path);
                    const [{ width }, { info }] = await Promise.all([sharp(file).metadata(), sharp(file).trim({ background: '#00000000' }).toBuffer({ resolveWithObject: true })]);
                    return { path, size: width, artwork: info.width };
                }),
            );
            assert.deepStrictEqual(measured, images);
        }),
    );

    suite.effect(
        'draws icons from another file in the colors and frame its options state',
        Effect.fnUntraced(function* () {
            const root = yield* writeExtension({ ...WORKER_MANIFEST, icons: { 16: 'icons/small.png' } }, { 'worker.ts': '', 'art/pen.svg': FULL_BLEED });
            const outDir = yield* buildExtension(root, {}, { icon: { file: 'art/pen.svg', theme: '#ff0000', frame: (width) => ({ _tag: 'Square', width: width * 3 }) } });
            const { data, info } = yield* Effect.promise(() => sharp(join(outDir, 'icons/small.png')).raw().toBuffer({ resolveWithObject: true }));
            assert.deepStrictEqual({ width: info.width, color: [...data.subarray(0, 3)] }, { width: 48, color: [255, 0, 0] });
        }),
    );

    suite.effect.each([
        { version: '84', config: {}, keepsSyntax: false },
        { version: '85.0.4183.83', config: {}, keepsSyntax: true },
        { version: '85', config: { build: { target: 'chrome84' } }, keepsSyntax: false },
    ])(
        'keeps logical assignment, new in Chrome 85, for minimum Chrome $version under $config: $keepsSyntax',
        Effect.fnUntraced(function* ({ version, config, keepsSyntax }) {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* writeExtension({ ...WORKER_MANIFEST, minimum_chrome_version: version }, { 'worker.ts': 'globalThis.name ||= "untitled";' });
            const worker = yield* Effect.flatMap(buildExtension(root, config), (outDir) => fs.readFileString(join(outDir, 'worker.js')));
            assert.strictEqual(worker.includes('||='), keepsSyntax);
        }),
    );

    suite.effect(
        'builds each content script into one classic file, copies the other files its manifest names, and leaves scripts of its public folder alone',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const files = { 'content.css': ':root { accent-color: teal; }', 'guide.txt': 'Drag to measure', 'policy.json': '{ "type": "object" }', 'rules/ads.json': '[]' };
            const root = yield* writeExtension(
                {
                    ...MANIFEST,
                    content_scripts: [{ matches: ['https://drawings.test/*'], js: ['vendor.js', 'pages/content.js'], css: ['content.css', 'print.css'] }],
                    storage: { managed_schema: 'policy.json' },
                    declarative_net_request: { rule_resources: [{ id: 'ads', enabled: true, path: 'rules/ads.json' }] },
                    web_accessible_resources: [{ resources: ['guide.txt', 'pages/content.js', '*.ts'], matches: ['https://drawings.test/*'] }],
                },
                { ...files, 'public/vendor.js': 'var unit = "mm";', 'public/print.css': ':root { accent-color: gray; }', 'pages/content.ts': 'import { label } from "./label"; const unit = globalThis.unit; globalThis.labels.push(label(unit));', 'pages/label.ts': 'export const label = (unit: string) => `4 ${unit}`;' },
            );
            const outDir = yield* buildExtension(root);
            const page = createContext({ labels: [] });
            const scripts = yield* Effect.forEach(['vendor.js', 'pages/content.js'], (path) => fs.readFileString(join(outDir, path)));
            scripts.forEach((script) => {
                runInContext(script, page);
            });
            assert.deepStrictEqual({ ...page }, { labels: ['4 mm'], unit: 'mm' });
            assert.isFalse(yield* fs.exists(join(outDir, 'pages/content.ts')));
            assert.deepStrictEqual(yield* Effect.all(Record.map(files, (_, path) => fs.readFileString(join(outDir, path)))), files);
        }),
    );

    suite.effect(
        'compiles injected code under the mode and constants of its build',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* writeExtension(WORKER_MANIFEST, {
                'worker.ts': 'import { path } from "./ruler.ts?script"; import { unit } from "./unit.ts?function"; console.log(JSON.stringify([path, unit()]));',
                'ruler.ts': 'globalThis.labels.push(UNIT, import.meta.env.MODE);',
                'unit.ts': 'export const unit = () => [UNIT, import.meta.env.MODE];',
            });
            const outDir = yield* buildExtension(root, { mode: 'staging', define: { UNIT: '"mm"' } });
            const [path, unit] = yield* Effect.flatMap(runWorker(outDir), Schema.decodeUnknownEffect(Schema.Tuple([Schema.String, Schema.Unknown])));
            const page = createContext({ labels: [] });
            runInContext(yield* fs.readFileString(join(outDir, path)), page);
            assert.deepStrictEqual([{ ...page }, unit], [{ labels: ['mm', 'staging'] }, ['mm', 'staging']]);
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
            assert.deepStrictEqual(yield* Effect.flatMap(buildExtension(root, {}, { plugins: () => [UNITS_MODULE] }), runWorker), ['4 x 7 mm', 28]);
        }),
    );

    suite.effect(
        'writes each script as a classic script a page can run again, sharing no declaration with it',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* writeExtension(WORKER_MANIFEST, {
                'worker.ts': 'import { path as ruler } from "./ruler.ts?script"; import { path as nested } from "./grid/ruler.ts?script"; console.log(JSON.stringify([ruler, nested]));',
                'ruler.ts': 'import { unit } from "virtual:units"; export const label = unit; globalThis.labels.push(label);',
                'grid/ruler.ts': 'const label = "grid"; globalThis.labels.push(label);',
            });
            const outDir = yield* buildExtension(root, {}, { plugins: () => [UNITS_MODULE] });
            const paths = yield* Effect.flatMap(runWorker(outDir), Schema.decodeUnknownEffect(Schema.Tuple([Schema.String, Schema.String])));
            const scripts = yield* Effect.forEach(paths, (path) => fs.readFileString(join(outDir, path)));
            const page = createContext({ labels: [] });
            [...scripts, ...scripts].forEach((script) => {
                runInContext(script, page);
            });
            assert.deepStrictEqual({ ...page }, { labels: ['mm', 'grid', 'mm', 'grid'] });
        }),
    );

    suite.effect(
        'writes scripts of one name from two folders apart, one of them outside its root',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const parent = yield* writeExtension(MANIFEST, {
                'ruler.ts': 'globalThis.labels.push("outside");',
                'extension/manifest.json': yield* Schema.encodeEffect(Json)(WORKER_MANIFEST),
                'extension/worker.ts': 'import { path as outside } from "../ruler.ts?script"; import { path as inside } from "./ruler.tsx?script"; console.log(JSON.stringify([outside, inside]));',
                'extension/ruler.tsx': 'globalThis.labels.push("inside");',
            });
            const outDir = yield* buildExtension(join(parent, 'extension'));
            const paths = yield* Effect.flatMap(runWorker(outDir), Schema.decodeUnknownEffect(Schema.Array(Schema.String)));
            const page = createContext({ labels: [] });
            const scripts = yield* Effect.forEach(paths, (path) => fs.readFileString(join(outDir, path)));
            scripts.forEach((script) => {
                runInContext(script, page);
            });
            assert.deepStrictEqual({ ...page }, { labels: ['outside', 'inside'] });
        }),
    );

    suite.effect(
        'writes a script again when a watched build runs for an edit elsewhere',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const source = (greeting: string) => `import { path } from "./ruler.ts?script"; console.log(JSON.stringify(["${greeting}", path]));`;
            const root = yield* writeExtension(WORKER_MANIFEST, { 'worker.ts': source('first'), 'ruler.ts': 'globalThis.labels.push("ruler");' });
            const outDir = join(root, 'unpacked');
            const built = yield* Queue.unbounded<string>();
            const watcher = yield* Effect.acquireRelease(
                Effect.promise(() => build({ configFile: false, root, logLevel: 'silent', build: { outDir, watch: {} }, plugins: [extensionVite()] })),
                (watching) => Effect.promise(async () => ('close' in watching ? watching.close() : undefined)),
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
            const page = createContext({ labels: [] });
            runInContext(yield* fs.readFileString(join(outDir, path)), page);
            assert.deepStrictEqual([greeting, { ...page }], ['second', { labels: ['ruler'] }]);
        }, Effect.scoped),
    );
});
