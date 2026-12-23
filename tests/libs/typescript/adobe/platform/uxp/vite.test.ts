import { pathToFileURL } from 'node:url';
import { runInNewContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { UxpManifest } from '@rasm/uxp/manifest';
import { uxpConfig } from '@rasm/uxp/vite.node';
import { Array, Cause, Effect, FileSystem, Formatter, Number, Path, Predicate, Result, Schema, SemVer, Struct, UndefinedOr } from 'effect';
import sharp from 'sharp';
import { build, mergeConfig } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const ADOBE = { toolbar: 23, pluginList: 24 } as const;
const SCALES = [1, 2] as const;
const TONES = { lightest: '0,0,0', light: '0,0,0', medium: '255,255,255', dark: '255,255,255', darkest: '255,255,255' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Row extends Schema.Opaque<Row>()(Schema.Struct({ path: Schema.String, scale: Schema.Array(Schema.Int), theme: Schema.NonEmptyArray(Schema.Literals(Struct.keys(TONES))), species: Schema.Tuple([Schema.Literals(['toolbar', 'pluginList'])]) })) {}
const Written = Schema.fromJsonString(
    Schema.Struct({
        main: Schema.String,
        host: Schema.Struct({ minVersion: Schema.SemVerFromString, data: Schema.Struct({ loadEvent: Schema.String }) }),
        icons: Schema.Array(Row),
        entrypoints: Schema.Tuple([Schema.Struct({ id: Schema.String, icons: Row.pipe(Schema.Array, Schema.optionalKey) }), Schema.Struct({ id: Schema.String, icons: Schema.Array(Row) })]),
        requiredPermissions: Schema.Struct({ network: Schema.Struct({ domains: Schema.Array(Schema.String) }) }),
        featureFlags: Schema.Struct({ unhandledRejection: Schema.Boolean }),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
const pixels = (file: string) => Effect.promise(() => sharp(file).ensureAlpha().raw().toBuffer({ resolveWithObject: true })).pipe(Effect.map(({ data, info }) => ({ width: info.width, height: info.height, pixels: Array.chunksOf(Array.fromIterable(data), 4) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const STATED = { manifestVersion: 5, id: 'app.rasm.test', name: 'Test', version: '0.1.0', host: { app: 'PS', minVersion: '27.11.0' }, requiredPermissions: {} } as const;
const COMMAND = { id: 'reset', label: 'Reset', type: 'command' } as const;
const PANEL = { id: 'typesetting', label: 'Typesetting', type: 'panel' } as const;
const LINK = { server: 'atelier', url: 'http://localhost:8080/', domain: 'ws://localhost:8080' } as const;
const ICON = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 23 23" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M4.25 11.5H18.75"/></svg>';
const built = Effect.fnUntraced(function* (manifest: object, main: string, options?: { readonly link?: URL | undefined; readonly icon?: string }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* fs.makeDirectory(path.join(folder, 'icons'));
    const link = options === undefined ? new URL(LINK.url) : options.link;
    const config = path.join(folder, '.mcp.json');
    yield* Effect.all(
        [
            fs.writeFileString(path.join(folder, UxpManifest.file), yield* encodeJson(manifest)),
            fs.writeFileString(path.join(folder, 'package.json'), yield* encodeJson({ name: STATED.id, version: STATED.version })),
            fs.writeFileString(path.join(folder, 'main.ts'), main),
            fs.writeFileString(path.join(folder, 'icons', `${PANEL.id}.svg`), options?.icon ?? ICON),
            ...Array.fromNullishOr(link).map((url) => Effect.flatMap(encodeJson({ mcpServers: { [LINK.server]: { url: url.href } } }), (text) => fs.writeFileString(config, text))),
        ],
        { discard: true },
    );
    const out = path.join(folder, 'out');
    yield* Effect.tryPromise({
        try: () => build(mergeConfig(uxpConfig({ link: UndefinedOr.map(link, () => ({ config: pathToFileURL(config), server: LINK.server })) }), { configFile: false, root: folder, logLevel: 'silent', build: { outDir: out } })),
        catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)),
    });
    return { out, text: yield* fs.readFileString(path.join(out, UxpManifest.file)) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('uxpConfig', (suite) => {
    suite.effect(
        'writes the entry file, a host floor loaded at host startup, and the unhandled rejection flag into the manifest',
        Effect.fnUntraced(function* () {
            const { text } = yield* built({ ...STATED, entrypoints: [COMMAND, PANEL] }, 'export {};\n');
            const written = yield* Schema.decodeEffect(Written)(text);
            yield* Schema.decodeEffect(UxpManifest.Json)(text);
            assert.deepStrictEqual([written.main, SemVer.format(written.host.minVersion), written.host.data.loadEvent, written.featureFlags.unhandledRejection], ['main.js', '27.11.0', 'startup', true]);
        }),
    );

    suite.effect(
        'gives the plugin list and each panel, never a command, icons of both scales in every theme, black for light themes and white for dark ones',
        Effect.fnUntraced(function* () {
            const [{ out, text }, { join }] = yield* Effect.all([built({ ...STATED, entrypoints: [COMMAND, PANEL] }, 'export {};\n'), Path.Path]);
            const written = yield* Schema.decodeEffect(Written)(text);
            const [command, panel] = written.entrypoints;
            const rows = [...written.icons, ...panel.icons];
            assert.isFalse(Predicate.hasProperty(command, 'icons'));
            assert.sameMembers(Array.flatMap(written.icons, Struct.get('theme')), Struct.keys(TONES));
            assert.sameMembers(Array.flatMap(panel.icons, Struct.get('theme')), Struct.keys(TONES));
            const variants = Array.cartesianWith(rows, SCALES, (row, scale) => ({ file: join(out, row.path.replace(/\.png$/v, `@${scale}x.png`)), side: ADOBE[row.species[0]] * scale, tone: Array.dedupe(Array.map(row.theme, (each) => TONES[each])) }));
            const images = yield* Effect.forEach(variants, ({ file }) => pixels(file));
            assert.deepStrictEqual(
                Array.zipWith(variants, images, ({ file }, image) => [file, image.width, image.height, Array.dedupe(Array.filterMap(image.pixels, ([red, green, blue, alpha = 0]) => (alpha > 0 ? Result.succeed(`${red},${green},${blue}`) : Result.failVoid)))]),
                Array.map(variants, ({ file, side, tone }) => [file, side, side, tone]),
            );
        }),
    );

    suite.effect.each([
        { app: 'PS', link: new URL(LINK.url), domains: [LINK.domain], loadEvent: 'startup' },
        { app: 'PS', link: new URL('https://example.test:9443/app?q=1'), domains: ['wss://example.test:9443'], loadEvent: 'startup' },
        { app: 'ID', link: undefined, domains: ['https://already.test'], loadEvent: 'use' },
    ] as const)(
        'replaces the stated network domains with the WebSocket origin of link $link, keeping them with no link, and loads $app at $loadEvent',
        Effect.fnUntraced(function* ({ app, link, domains, loadEvent }) {
            const { text } = yield* built({ ...STATED, entrypoints: [PANEL], host: { app, minVersion: '27.11.0', data: { loadEvent: 'use' } }, requiredPermissions: { network: { domains: ['https://already.test'] } } }, 'export {};\n', { link });
            const decoded = yield* Schema.decodeEffect(UxpManifest.Json)(text);
            assert.deepStrictEqual([decoded.requiredPermissions.network?.domains, decoded.host.data?.loadEvent], [domains, loadEvent]);
        }),
    );

    suite.effect.each([
        { app: 'PS', opacity: 204 },
        { app: 'ID', opacity: 166 },
    ] as const)(
        'draws $app icons at its host opacity $opacity',
        Effect.fnUntraced(function* ({ app, opacity }) {
            const { join } = yield* Path.Path;
            const { out } = yield* built({ ...STATED, entrypoints: [PANEL], host: { app, minVersion: '27.11.0' } }, 'export {};\n');
            const image = yield* pixels(join(out, 'icons', `${PANEL.id}-light@2x.png`));
            assert.closeTo(
                Array.reduce(image.pixels, 0, (max, pixel) => Number.max(max, pixel[3] ?? 0)),
                opacity,
                1,
            );
        }),
    );

    suite.effect(
        'requires an adobe: host module by its bare UXP name and bundles the WHATWG encodings the host lacks',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const { out } = yield* built({ ...STATED, entrypoints: [] }, "import { entrypoints } from 'adobe:uxp';\nexport const ready = entrypoints;\nexport const decode = (bytes: Uint8Array) => new TextDecoder('windows-1252').decode(bytes);\n");
            const entrypoints = { setup: () => undefined };
            const module = { exports: {} };
            const answered: unknown = runInNewContext(`${yield* fs.readFileString(path.join(out, 'main.js'))}\n[module.exports.ready, module.exports.decode(new Uint8Array([128]))];`, { module, exports: module.exports, require: hostRequire({ uxp: { entrypoints } }) });
            assert.deepStrictEqual(answered, [entrypoints, '€']);
        }),
    );

    suite.effect.each(['node:fs', 'fs'])(
        'refuses a Node builtin import %s that the UXP host lacks',
        Effect.fnUntraced(function* (module) {
            assert.include((yield* Effect.flip(built({ ...STATED, entrypoints: [] }, `import { readFileSync } from '${module}';\nexport const read = readFileSync;\n`))).message, module);
        }),
    );

    suite.effect(
        'fails the bundle when a panel icon breaks its toolbar drawing grid',
        Effect.fnUntraced(function* () {
            assert.include((yield* Effect.flip(built({ ...STATED, entrypoints: [PANEL] }, 'export {};\n', { icon: ICON.replace('stroke-width="1.5"', 'stroke-width="4"') }))).message, `${PANEL.id}.svg`);
        }),
    );
});
