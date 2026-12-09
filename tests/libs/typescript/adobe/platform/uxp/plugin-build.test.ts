import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { UxpManifest } from '@rasm/uxp/manifest';
import { uxpConfig } from '@rasm/uxp/vite.node';
import { Array, Cause, Effect, FileSystem, Formatter, Path, Predicate, Result, Schema, Struct } from 'effect';
import sharp from 'sharp';
import { build, mergeConfig } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADOBE = { toolbar: 23, pluginList: 24 } as const;
const SCALES = [1, 2] as const;
const TONES = { lightest: '0,0,0', light: '0,0,0', medium: '255,255,255', dark: '255,255,255', darkest: '255,255,255' } as const;
const STATED = { manifestVersion: 5, id: 'app.rasm.test', name: 'Test', version: '0.1.0', host: { app: 'PS', minVersion: '27.11.0' }, requiredPermissions: {} } as const;
const COMMAND = { id: 'reset', label: 'Reset', type: 'command' } as const;
const PANEL = { id: 'typesetting', label: 'Typesetting', type: 'panel' } as const;
const ADDON = { addon: { name: 'Typesetting' } } as const;
const LINK = { url: 'http://localhost:8080/', domain: 'ws://localhost:8080' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Side = Schema.Union([Schema.Literals([23, 24]), Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 64 }))]);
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

const built = Effect.fnUntraced(function* (manifest: object, main: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* fs.makeDirectory(path.join(folder, 'icons'));
    const json = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
    yield* Effect.all(
        [
            fs.writeFileString(path.join(folder, 'manifest.json'), yield* json(manifest)),
            fs.writeFileString(path.join(folder, 'main.ts'), main),
            fs.writeFileString(path.join(folder, 'icons', `${PANEL.id}.svg`), '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 23 23" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M4.25 11.5H18.75"/></svg>'),
        ],
        { discard: true },
    );
    const out = path.join(folder, 'out');
    yield* Effect.tryPromise({
        try: () => build(mergeConfig(uxpConfig({ link: new URL(LINK.url) }), { configFile: false, root: folder, logLevel: 'silent', build: { outDir: out } })),
        catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)),
    });
    return { out, text: yield* fs.readFileString(path.join(out, UxpManifest.file)) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(UxpManifest, () => {
    it.each([
        { side: 'zero', width: 0 },
        { side: 'fractional', width: 23.5 },
    ])('refuses a square generic icon whose side is $side', ({ width }) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(UxpManifest)({ ...STATED, entrypoints: [], icons: [{ width, height: width, path: 'icons/plugin.png', species: ['generic'] }] })));
    });

    it.prop(
        'accepts icon exactly when square and every species it lists takes its side',
        { width: Side, height: Side, species: Schema.NonEmptyArray(Schema.Literals(['generic', 'toolbar', 'pluginList'])) },
        ({ width, height, species }) => {
            const decoded = Schema.decodeResult(UxpManifest)({ ...STATED, entrypoints: [], icons: [{ width, height, path: 'icons/plugin.png', species }] });
            assert.strictEqual(Result.isSuccess(decoded), width === height && species.every((kind) => kind === 'generic' || width === ADOBE[kind]));
        },
        { arbitrary: { seed: 2026 } },
    );

    it('refuses host naming no minVersion', () => {
        assert.isTrue(Result.isFailure(Schema.decodeUnknownResult(UxpManifest)({ ...STATED, host: { app: STATED.host.app }, entrypoints: [] })));
    });

    it.each([
        { named: 'no addon under manifest version 5', manifestVersion: 5, requiredPermissions: {}, addon: {}, accepted: true },
        { named: 'addon under manifest version 5 with enableAddon', manifestVersion: 5, requiredPermissions: { enableAddon: true }, addon: ADDON, accepted: false },
        { named: 'addon under manifest version 6 stating no enableAddon', manifestVersion: 6, requiredPermissions: {}, addon: ADDON, accepted: false },
        { named: 'addon under manifest version 6 with enableAddon false', manifestVersion: 6, requiredPermissions: { enableAddon: false }, addon: ADDON, accepted: false },
        { named: 'addon under manifest version 6 with enableAddon', manifestVersion: 6, requiredPermissions: { enableAddon: true }, addon: ADDON, accepted: true },
    ] as const)('decides $named as accepted $accepted', ({ manifestVersion, requiredPermissions, addon, accepted }) => {
        const decoded = Schema.decodeResult(UxpManifest)({ ...STATED, manifestVersion, entrypoints: [], requiredPermissions, ...addon });
        assert.strictEqual(Result.isSuccess(decoded), accepted);
    });
});

it.live(
    'writes the entry file, a host floor loaded at host startup, both icon roles at 1x and 2x in black for light and white for dark themes, the WebSocket origin of the link server as the one network domain, and the rejection flag',
    Effect.fnUntraced(function* () {
        const [{ out, text }, { join }] = yield* Effect.all([built({ ...STATED, entrypoints: [COMMAND, PANEL] }, 'export {};\n'), Path.Path]);
        const written = yield* Schema.decodeEffect(Written)(text);
        const [command, panel] = written.entrypoints;
        const rows = [...written.icons, ...panel.icons];
        yield* Schema.decodeEffect(UxpManifest.Json)(text);
        assert.deepStrictEqual([written.main, written.host.data.loadEvent], ['main.js', 'startup']);
        assert.isFalse(Predicate.hasProperty(command, 'icons'));
        assert.deepStrictEqual(Array.dedupe(Array.map(rows, ({ species: [species], scale }) => `${species} ${scale.join(',')}`)), ['pluginList 1,2', 'toolbar 1,2']);
        assert.sameMembers(Array.flatMap(written.icons, Struct.get('theme')), Struct.keys(TONES));
        assert.sameMembers(Array.flatMap(panel.icons, Struct.get('theme')), Struct.keys(TONES));
        const variants = Array.cartesianWith(rows, SCALES, (row, scale) => ({ file: join(out, row.path.replace(/\.png$/u, `@${scale}x.png`)), side: ADOBE[row.species[0]] * scale, tone: Array.dedupe(Array.map(row.theme, (each) => TONES[each])) }));
        const images = yield* Effect.forEach(variants, ({ file }) => Effect.promise(() => sharp(file).ensureAlpha().raw().toBuffer({ resolveWithObject: true })));
        assert.deepStrictEqual(
            Array.zipWith(variants, images, ({ file }, { data, info }) => [file, info.width, info.height, Array.dedupe(Array.filterMap(Array.chunksOf(Array.fromIterable(data), 4), ([red, green, blue, alpha = 0]) => (alpha > 0 ? Result.succeed(`${red},${green},${blue}`) : Result.failVoid)))]),
            Array.map(variants, ({ file, side, tone }) => [file, side, side, tone]),
        );
        assert.deepStrictEqual(written.requiredPermissions.network.domains, [LINK.domain]);
        assert.isTrue(written.featureFlags.unhandledRejection);
    }, Effect.provide(layer)),
);

it.live(
    'requires an adobe: host module by its bare UXP name and bundles the WHATWG encoding globals in place of the host ones',
    Effect.fnUntraced(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const { out } = yield* built({ ...STATED, entrypoints: [] }, "import { entrypoints } from 'adobe:uxp';\nexport const ready = entrypoints;\nexport const decode = (bytes: Uint8Array) => new TextDecoder('windows-1252').decode(bytes);\n");
        const [code, map] = yield* Effect.all([fs.readFileString(path.join(out, 'main.js')), Effect.flatMap(fs.readFileString(path.join(out, 'main.js.map')), Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ sources: Schema.Array(Schema.String) }))))]);
        assert.include(code, 'require("uxp")');
        assert.notInclude(code, 'adobe:');
        assert.isTrue(Array.some(map.sources, (source) => source.includes('@exodus/bytes/')));
    }, Effect.provide(layer)),
);

it.live(
    'refuses an entry importing a Node builtin the UXP host lacks, naming the import and its importer',
    Effect.fnUntraced(function* () {
        const { message } = yield* Effect.flip(built({ ...STATED, entrypoints: [] }, "import { readFileSync } from 'node:fs';\nexport const read = readFileSync;\n"));
        assert.match(message, /main\.ts imports node:fs/u);
    }, Effect.provide(layer)),
);
