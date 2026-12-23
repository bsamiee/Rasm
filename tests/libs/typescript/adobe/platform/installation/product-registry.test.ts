import { DatabaseSync } from 'node:sqlite';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ProductRegistry } from '@rasm/adobe-installation/product-registry';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Effect, FileSystem, Option, Order, Path, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const Version = Schema.NonEmptyArray(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 999 }))).check(Schema.isMaxLength(4));

// --- [OPERATIONS] ----------------------------------------------------------------------

const listProducts = Effect.fnUntraced(function* (registered: Parameters<typeof writeRegistry>[1], offered: readonly Installation[]) {
    const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const registry = path.join(yield* files.makeTempDirectoryScoped(), 'hdpim.db');
    yield* Effect.sync(() => writeRegistry(registry, registered));
    return yield* Effect.provideService(ProductRegistry.fromInstallations(offered), ProductRegistry, registry);
}, Effect.provide(layer));

// --- [FIXTURES] ------------------------------------------------------------------------

const DRAWING = { InstallDir: '/Applications/Adobe Drawing', AppLaunch: '[InstallDir]/Adobe.app/Contents/MacOS/Adobe', BuildVersion: '30.0.0.12' };
const PAINTING = { ...DRAWING, InstallDir: '/Applications/Adobe Painting' };

const makeInstallation = (folder: string, fields: Partial<Pick<Installation, 'name' | 'version' | 'build'>> = {}) =>
    Installation.make({
        url: pathToFileURL(`${folder}/Adobe.app/`),
        executable: Option.some(pathToFileURL(`${folder}/Adobe.app/Contents/MacOS/Adobe`)),
        identifier: 'com.adobe.sketch',
        name: 'Adobe Sketch',
        version: Option.some('30.0.0'),
        build: Option.some('30.0'),
        scriptable: Option.some(false),
        activationPolicy: 'regular',
        urlSchemes: Option.none(),
        appIntents: Option.some([]),
        ...fields,
    });
const writeRegistry = (file: string, products: readonly { readonly code: string; readonly properties: Readonly<Record<string, string>> }[]) => {
    using database = new DatabaseSync(file);
    const rows = Schema.encodeSync(Json)(products);
    database.exec('CREATE TABLE product_installation_info (SAPCode, ProductVersion, ProcessorFamily); CREATE TABLE product_installation_meta_info (SAPCode, ProductVersion, ProcessorFamily, Key, Value)');
    database.prepare("INSERT INTO product_installation_info SELECT value ->> 'code', key, '64Bit' FROM json_each(?)").run(rows);
    database.prepare("INSERT INTO product_installation_meta_info SELECT product.value ->> 'code', product.key, '64Bit', property.key, property.value FROM json_each(?) AS product, json_each(product.value, '$.properties') AS property").run(rows);
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('ProductRegistry.fromInstallations', () => {
    const unregistered = { product: 'com.adobe.sketch', channel: Option.none(), build: Option.some('30.0') };

    it.effect.each([
        { registered: 'a release', code: 'ILST', properties: DRAWING, expected: { product: 'ILST', channel: Option.some('release'), build: Option.some('30.0.0.12') } },
        { registered: 'a beta', code: 'ILSTBETA', properties: DRAWING, expected: { product: 'ILST', channel: Option.some('beta'), build: Option.some('30.0.0.12') } },
        { registered: 'a product coded BETA', code: 'BETA', properties: DRAWING, expected: { product: 'BETA', channel: Option.some('release'), build: Option.some('30.0.0.12') } },
        { registered: 'an empty build', code: 'ILST', properties: { ...DRAWING, BuildVersion: '' }, expected: { product: 'ILST', channel: Option.some('release'), build: Option.some('30.0') } },
        { registered: 'a folder ending in a slash', code: 'ILST', properties: { ...DRAWING, InstallDir: `${DRAWING.InstallDir}/` }, expected: { product: 'ILST', channel: Option.some('release'), build: Option.some('30.0.0.12') } },
        { registered: 'no executable', code: 'ILST', properties: { ...DRAWING, AppLaunch: '' }, expected: unregistered },
        { registered: 'another folder', code: 'ILST', properties: PAINTING, expected: unregistered },
    ])(
        'reads $expected for an installation whose registry holds $registered',
        Effect.fnUntraced(function* ({ code, properties, expected }) {
            const products = yield* listProducts([{ code, properties }], [makeInstallation(DRAWING.InstallDir)]);
            assert.deepStrictEqual(products.map(Struct.pick(['product', 'channel', 'build'])), [expected]);
        }),
    );

    it.effect(
        'lists installations by bundle identifier where no registry exists',
        Effect.fnUntraced(function* () {
            const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const missing = path.join(yield* files.makeTempDirectoryScoped(), 'hdpim.db');
            const products = yield* Effect.provideService(ProductRegistry.fromInstallations([makeInstallation(DRAWING.InstallDir)]), ProductRegistry, missing);
            assert.deepStrictEqual(products.map(Struct.pick(['product', 'channel', 'build'])), [unregistered]);
        }, Effect.provide(layer)),
    );

    it.effect(
        'leaves out an installation without a version',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* listProducts([], [makeInstallation(DRAWING.InstallDir, { version: Option.none() })]), []);
        }),
    );

    it.effect.each([
        { later: 'a newer release', earlier: 'a beta', codes: ['ILST', 'ILSTBETA'], fields: [{ version: Option.some('31.0.0') }, { version: Option.some('30.0.0') }] },
        { later: 'version 26.3', earlier: 'version 26.10', codes: [], fields: [{ version: Option.some('26.3') }, { version: Option.some('26.10') }] },
        { later: 'build 400', earlier: 'build 3749', codes: [], fields: [{ build: Option.some('28.2.0.400') }, { build: Option.some('28.2.0.3749') }] },
        { later: 'a product named Painting', earlier: 'one named Drawing', codes: ['PNTG', 'DRWG'], fields: [{ name: 'Painting' }, { name: 'Drawing' }] },
    ] as const)(
        'lists $earlier before $later',
        Effect.fnUntraced(function* ({ codes, fields: [later, earlier] }) {
            const offered = [makeInstallation(PAINTING.InstallDir, later), makeInstallation(DRAWING.InstallDir, earlier)];
            const products = yield* listProducts(
                codes.map((code, index) => ({ code, properties: { ...(index === 0 ? PAINTING : DRAWING), BuildVersion: '' } })),
                offered,
            );
            assert.deepStrictEqual(
                products.map(({ url }) => url.pathname),
                offered.toReversed().map(({ url }) => url.pathname),
            );
        }),
    );
});

describe('ProductRegistry.VersionOrder', () => {
    const positional = Order.mapInput(Order.Number, (segments: readonly number[]) => segments.reduce((value, segment) => value * 1000 + segment, 0) * 1000 ** (4 - segments.length));

    it.prop('orders versions as base 1000 numbers with segments for digits', { left: Version, right: Version }, ({ left, right }) => {
        assert.strictEqual(ProductRegistry.VersionOrder(left.join('.'), right.join('.')), positional(left, right));
    });

    it('treats missing segments as zero', () => {
        assert.strictEqual(ProductRegistry.VersionOrder('1.0', '1.0.0'), 0);
    });
});
