import { fileURLToPath, pathToFileURL } from 'node:url';
import { createContext, runInContext, runInNewContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { McpConfig } from '@rasm/mcp/config';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { UxpManifest } from '@rasm/uxp/manifest';
import { uxpVite } from '@rasm/uxp/vite.node';
import { Array, Cause, Effect, FileSystem, Formatter, Path, Predicate, Result, Schema, Struct, UndefinedOr } from 'effect';
import sharp from 'sharp';
import { build, mergeConfig } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const ADOBE = { toolbar: 23, pluginList: 24 } as const;
const SCALES = [1, 2] as const;
const TONES = { lightest: '0,0,0', light: '0,0,0', medium: '255,255,255', dark: '255,255,255', darkest: '255,255,255' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Row extends Schema.Opaque<Row>()(Schema.Struct({ path: Schema.String, scale: Schema.Array(Schema.Int), theme: Schema.NonEmptyArray(Schema.Literals(Struct.keys(TONES))), species: Schema.Tuple([Schema.Literals(['toolbar', 'pluginList'])]) })) {}
const Written = Schema.fromJsonString(Schema.Struct({ icons: Schema.Array(Row), entrypoints: Schema.Tuple([Schema.Struct({ id: Schema.String, icons: Row.pipe(Schema.Array, Schema.optionalKey) }), Schema.Struct({ id: Schema.String, icons: Schema.Array(Row) })]) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const MANIFEST = { manifestVersion: 5, id: 'app.rasm.test', name: 'Test', version: '0.1.0', host: { app: 'PS', minVersion: '27.11.0' }, requiredPermissions: {} } as const;
const COMMAND = { id: 'reset', label: 'Reset', type: 'command' } as const;
const PANEL = { id: 'typesetting', label: 'Typesetting', type: 'panel' } as const;
const ROW = { path: 'art/stated.png', width: 23, height: 23, scale: [1, 2], theme: ['all'], species: ['generic'] } as const;
const LINK = { server: 'atelier', url: 'http://localhost:8080/', domain: 'ws://localhost:8080' } as const;
const MODERN = "[[1, 2].values().map((each) => each * 2).toArray(), [...new Set([1, 2]).union(new Set([3]))], Promise.withResolvers().promise instanceof Promise && Promise.try(() => 1) instanceof Promise, Iterator.from([3, 4]).reduce((sum, each) => sum + each)].join('|')";
const ICON = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 23 23" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M4.25 11.5H18.75"/></svg>';
const buildPlugin = Effect.fnUntraced(function* (manifest: object, main: string, options?: { readonly link?: URL | undefined; readonly icon?: string; readonly encodings?: NonNullable<Parameters<typeof uxpVite>[0]>['encodings'] }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* fs.makeDirectory(path.join(folder, 'icons'));
    const link = options === undefined ? new URL(LINK.url) : options.link;
    const config = path.join(folder, '.mcp.json');
    yield* Effect.all(
        [
            fs.writeFileString(path.join(folder, UxpManifest.file), yield* encodeJson(manifest)),
            fs.writeFileString(path.join(folder, 'package.json'), yield* encodeJson({ name: MANIFEST.id, version: MANIFEST.version })),
            fs.writeFileString(path.join(folder, 'main.ts'), main),
            fs.writeFileString(path.join(folder, 'icons', `${PANEL.id}.svg`), options?.icon ?? ICON),
            ...Array.fromNullishOr(link).map((url) => Effect.flatMap(encodeJson({ mcpServers: { [LINK.server]: { url: url.href } } }), (text) => fs.writeFileString(config, text))),
        ],
        { discard: true },
    );
    const out = path.join(folder, 'out');
    yield* Effect.tryPromise({
        try: () =>
            build(mergeConfig(uxpVite({ encodings: options?.encodings, link: UndefinedOr.map(link, () => McpConfig.serverUrl(pathToFileURL(config), LINK.server)), watch: Array.fromNullishOr(link).map(() => pathToFileURL(config)) }), { configFile: false, root: folder, logLevel: 'silent', build: { outDir: out } })),
        catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)),
    });
    return { out, text: yield* fs.readFileString(path.join(out, UxpManifest.file)) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('uxpVite', (suite) => {
    suite.effect.each([
        { app: 'PS', opacity: 204 },
        { app: 'ID', opacity: 166 },
    ] as const)(
        'gives the plugin list and each panel, never a command, icons of both scales in every theme, black for light themes and white for dark ones, at the opacity $opacity $app draws its own with',
        Effect.fnUntraced(function* ({ app, opacity }) {
            const [{ out, text }, { join }] = yield* Effect.all([buildPlugin({ ...MANIFEST, host: { app, minVersion: '27.11.0' }, entrypoints: [COMMAND, PANEL] }, 'export {};\n'), Path.Path]);
            const writtenManifest = yield* Schema.decodeEffect(Written)(text);
            const [command, panel] = writtenManifest.entrypoints;
            const rows = [...writtenManifest.icons, ...panel.icons];
            assert.isFalse(Predicate.hasProperty(command, 'icons'));
            assert.sameMembers(Array.flatMap(writtenManifest.icons, Struct.get('theme')), Struct.keys(TONES));
            assert.sameMembers(Array.flatMap(panel.icons, Struct.get('theme')), Struct.keys(TONES));
            const variants = Array.cartesianWith(rows, SCALES, (row, scale) => ({ file: join(out, row.path.replace(/\.png$/v, `@${scale}x.png`)), side: ADOBE[row.species[0]] * scale, tone: Array.dedupe(Array.map(row.theme, (each) => TONES[each])) }));
            const images = yield* Effect.forEach(variants, ({ file }) => Effect.promise(() => sharp(file).ensureAlpha().raw().toBuffer({ resolveWithObject: true })));
            assert.deepStrictEqual(
                Array.zipWith(variants, images, ({ file }, { data, info }) => [file, info.width, info.height, Array.dedupe(Array.filterMap(Array.chunksOf(Array.fromIterable(data), 4), ([red, green, blue, alpha = 0]) => (alpha > 0 ? Result.succeed(`${red},${green},${blue}`) : Result.failVoid)))]),
                Array.map(variants, ({ file, side, tone }) => [file, side, side, tone]),
            );
            const strongest = yield* Effect.forEach(variants, ({ file }) =>
                Effect.promise(() =>
                    sharp(file)
                        .stats()
                        .then(({ channels }) => channels[3]?.max),
                ),
            );
            assert.deepStrictEqual(Array.dedupe(strongest), [opacity]);
        }),
    );

    suite.effect.each([
        { app: 'PS', link: new URL(LINK.url), domains: [LINK.domain], loadEvent: 'startup' },
        { app: 'PS', link: new URL('https://example.test:9443/app?q=1'), domains: ['wss://example.test:9443'], loadEvent: 'startup' },
        { app: 'PS', link: new URL('wss://example.test:9443/app'), domains: ['wss://example.test:9443'], loadEvent: 'startup' },
        { app: 'PS', link: new URL('ws://example.test:9080/app'), domains: ['ws://example.test:9080'], loadEvent: 'startup' },
        { app: 'ID', link: undefined, domains: ['https://already.test'], loadEvent: 'use' },
    ] as const)(
        'replaces the stated network domains with the WebSocket origin of link $link, keeping them with no link, and loads $app at $loadEvent',
        Effect.fnUntraced(function* ({ app, link, domains, loadEvent }) {
            const { text } = yield* buildPlugin({ ...MANIFEST, entrypoints: [PANEL], host: { app, minVersion: '27.11.0', data: { loadEvent: 'use' } }, requiredPermissions: { network: { domains: ['https://already.test'] } } }, 'export {};\n', { link });
            const pluginManifest = yield* Schema.decodeEffect(UxpManifest.Json)(text);
            assert.deepStrictEqual([pluginManifest.requiredPermissions.network?.domains, pluginManifest.host.data?.loadEvent, pluginManifest.featureFlags], [domains, loadEvent, { unhandledRejection: true, uncaughtException: true }]);
        }),
    );

    suite.effect(
        'names a main script that requires an adobe: host module by its bare UXP name and bundles the WHATWG encodings the host lacks',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const { out, text } = yield* buildPlugin({ ...MANIFEST, entrypoints: [] }, "import { entrypoints } from 'adobe:uxp';\nexport const ready = entrypoints;\nexport const decode = (bytes: Uint8Array) => new TextDecoder('windows-1252').decode(bytes);\n");
            const { main } = yield* Schema.decodeEffect(UxpManifest.Json)(text);
            const entrypoints = { setup: () => undefined };
            const module = { exports: {} };
            const result: unknown = runInNewContext(`${yield* fs.readFileString(path.join(out, main ?? ''))}\n[module.exports.ready, module.exports.decode(new Uint8Array([128]))];`, { module, exports: module.exports, require: fakeRequire({ uxp: { entrypoints } }) });
            assert.deepStrictEqual(result, [entrypoints, '€']);
        }),
    );

    suite.effect(
        'keeps the icons a manifest states, and asks no drawing for them',
        Effect.fnUntraced(function* () {
            const pluginIcon = { ...ROW, width: 24, height: 24 };
            const { text } = yield* buildPlugin({ ...MANIFEST, icons: [pluginIcon], entrypoints: [{ ...PANEL, id: 'undrawn', icons: [ROW] }] }, 'export {};\n');
            const { icons, entrypoints } = yield* Schema.decodeEffect(UxpManifest.Json)(text);
            assert.deepStrictEqual([icons, entrypoints[0]], [[pluginIcon], { ...PANEL, id: 'undrawn', icons: [ROW] }]);
        }),
    );

    suite.effect.each([
        { encodings: undefined, expected: 'no such encoding' },
        { encodings: 'full', expected: '日本' },
    ] as const)(
        'reads Shift JIS as $expected with the encodings $encodings',
        Effect.fnUntraced(function* ({ encodings, expected }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const { out, text } = yield* buildPlugin({ ...MANIFEST, entrypoints: [] }, "export const decode = (bytes: Uint8Array) => new TextDecoder('shift_jis').decode(bytes);\n", { encodings });
            const { main } = yield* Schema.decodeEffect(UxpManifest.Json)(text);
            const module = { exports: {} };
            const code = `${yield* fs.readFileString(path.join(out, main ?? ''))}\n(() => { try { return module.exports.decode(new Uint8Array([147, 250, 150, 123])); } catch { return 'no such encoding'; } })();`;
            assert.strictEqual(runInNewContext(code, { module, exports: module.exports }), expected);
        }),
    );

    suite.effect(
        'gives code that runs in the host the iterator, set and promise methods its engine lacks',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const { out, text } = yield* buildPlugin({ ...MANIFEST, entrypoints: [] }, `export { UxpHost } from ${Formatter.formatJson(fileURLToPath(import.meta.resolve('@rasm/uxp/host')))};\n`);
            const { main } = yield* Schema.decodeEffect(UxpManifest.Json)(text);
            const module = { exports: {} };
            const engine = createContext({ module, exports: module.exports, URL, performance, console, fetch, Blob, ReadableStream, Headers, Request, Response, FormData, URLSearchParams, AbortController, require: fakeRequire({}) });
            runInContext(
                `
    const iterators = Object.getPrototypeOf(Object.getPrototypeOf([].values()));
    Reflect.ownKeys(iterators).filter((name) => name !== Symbol.iterator).forEach((name) => delete iterators[name]);
    ['union', 'intersection', 'difference', 'symmetricDifference', 'isSubsetOf', 'isSupersetOf', 'isDisjointFrom'].forEach((name) => delete Set.prototype[name]);
    ['withResolvers', 'try'].forEach((name) => delete Promise[name]);
    delete globalThis.Iterator;
`,
                engine,
            );
            assert.throws(() => {
                runInContext(MODERN, engine);
            });
            runInContext(yield* fs.readFileString(path.join(out, main ?? '')), engine);
            assert.strictEqual(runInContext(MODERN, engine), '2,4|1,2,3|true|7');
        }),
    );

    suite.effect.each(['node:fs', 'fs'])(
        'refuses a Node builtin import %s that the UXP host lacks',
        Effect.fnUntraced(function* (module) {
            assert.include((yield* Effect.flip(buildPlugin({ ...MANIFEST, entrypoints: [] }, `import { readFileSync } from '${module}';\nexport const read = readFileSync;\n`))).message, module);
        }),
    );

    suite.effect(
        'fails the bundle when a panel icon breaks its toolbar drawing grid',
        Effect.fnUntraced(function* () {
            assert.include((yield* Effect.flip(buildPlugin({ ...MANIFEST, entrypoints: [PANEL] }, 'export {};\n', { icon: ICON.replace('stroke-width="1.5"', 'stroke-width="4"') }))).message, `${PANEL.id}.svg`);
        }),
    );
});
