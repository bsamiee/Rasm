import { DatabaseSync } from 'node:sqlite';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Installation } from '@rasm/macos-automation/application/installation';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, FileSystem, HashMap, Option, Order, Path, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const Version = Schema.NonEmptyArray(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 999 }))).check(Schema.isMaxLength(4));

// --- [OPERATIONS] ----------------------------------------------------------------------

const listProducts = Effect.fnUntraced(function* (registration: Parameters<typeof writeRegistry>[1], installations: readonly Installation[]) {
    const path = yield* Path.Path;
    const registry = path.join(yield* temporaryFolder({}), 'hdpim.db');
    yield* Effect.sync(() => writeRegistry(registry, registration));
    return yield* (yield* AdobeInstallation.make({ registry })).identify(installations);
}, Effect.provide(layer));
const readLogs = Effect.fnUntraced(function* (application: { readonly name: string; readonly version: string }, folders: readonly string[]) {
    const library = yield* temporaryFolder(Record.fromIterableWith(folders, (folder) => [`Logs/Adobe/${folder}/UXPLogs_1.log`, '']));
    const { logs } = yield* AdobeInstallation.make({ library });
    return { logs: yield* logs({ name: application.name, version: Option.some(application.version) }), urlOf: (folder: string) => pathToFileURL(`${library}/Logs/Adobe/${folder}`) };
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

const UNIFIED_PANEL = 'Adobe Sketch.app/Contents/Required/UXP/com.adobe.unifiedpanel/locale';
const RELEASE = 'Adobe Sketch [Lab] 31.0 Settings/en_US/Beta/.runConfig';
const BETA = 'Adobe Sketch [Lab] 31.1 Beta Settings/en_US/Beta/.runConfig';
const BUNDLE_BETA = 'Adobe Paint [Lab] (Beta) 31.1 Beta Settings/en_US/Beta/.runConfig';
const SETTINGS = [RELEASE, BETA, BUNDLE_BETA, 'Adobe Sketch L 31.0 Settings/en_US/Beta/.runConfig'];

const CATALOGS = [
    {
        meta: { host: 'phxs' },
        items: [
            { name: 'Brush Tool', itemId: 'paintbrushTool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: 'photoshop/using/tool-techniques/brush-tool' }] },
            { name: 'Ruler Tool', itemId: 'rulerTool', context: { trigger: 'tool_technique' } },
            { name: 'Zoom Tool', itemId: 'zoomTool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: '' }] },
            { name: 'Panel Tip', itemId: 'uniqueNonToolTechnique', context: { trigger: 'panel_tip' } },
            { name: 'Contextless Item', itemId: 'contextlessTool' },
            { name: 'Nameless Tool', itemId: '', context: { trigger: 'tool_technique' } },
        ],
    },
    { meta: { host: 'ilst' }, items: [{ name: 'Paintbrush Tool', itemId: 'Adobe Brush Tool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: 'illustrator/using/tool-techniques/paintbrush-tool' }] }] },
];

const UNVERSIONED = { version: Option.none<string>(), build: Option.none<string>() };
const installCatalogs = Effect.gen(function* () {
    const encodedCatalogs = yield* Effect.forEach(CATALOGS, (catalog) => Schema.encodeEffect(Json)(catalog));
    const persian = yield* Schema.encodeEffect(Json)({ meta: { host: 'phxs' }, items: [{ name: 'ابزار قلم‌مو', itemId: 'paintbrushTool', context: { trigger: 'tool_technique' } }] });
    const folder = yield* temporaryFolder({ ...Record.fromIterableWith(encodedCatalogs.entries(), ([index, catalog]) => [`${UNIFIED_PANEL}/en/${index}/curatedContent.json`, catalog]), [`${UNIFIED_PANEL}/fa/0/curatedContent.json`]: persian });
    return pathToFileURL(`${folder}/Adobe Sketch.app/`);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('AdobeInstallation.identify', () => {
    const unregisteredProduct = { product: 'com.adobe.sketch', channel: Option.none(), build: Option.some('30.0') };

    it.effect.each([
        { registration: 'a release', code: 'ILST', properties: DRAWING, expected: { product: 'ILST', channel: Option.some('release'), build: Option.some('30.0.0.12') } },
        { registration: 'a beta', code: 'ILSTBETA', properties: DRAWING, expected: { product: 'ILST', channel: Option.some('beta'), build: Option.some('30.0.0.12') } },
        { registration: 'a product coded BETA', code: 'BETA', properties: DRAWING, expected: { product: 'BETA', channel: Option.some('release'), build: Option.some('30.0.0.12') } },
        { registration: 'an empty build', code: 'ILST', properties: { ...DRAWING, BuildVersion: '' }, expected: { product: 'ILST', channel: Option.some('release'), build: Option.some('30.0') } },
        { registration: 'a folder ending in a slash', code: 'ILST', properties: { ...DRAWING, InstallDir: `${DRAWING.InstallDir}/` }, expected: { product: 'ILST', channel: Option.some('release'), build: Option.some('30.0.0.12') } },
        { registration: 'no executable', code: 'ILST', properties: { ...DRAWING, AppLaunch: '' }, expected: unregisteredProduct },
        { registration: 'another folder', code: 'ILST', properties: PAINTING, expected: unregisteredProduct },
    ])(
        'reads $expected for an installation whose registry holds $registration',
        Effect.fnUntraced(function* ({ code, properties, expected }) {
            const products = yield* listProducts([{ code, properties }], [makeInstallation(DRAWING.InstallDir)]);
            assert.deepStrictEqual(products.map(Struct.pick(['product', 'channel', 'build'])), [expected]);
        }),
    );

    it.effect(
        'lists installations by bundle identifier where no registry exists',
        Effect.fnUntraced(function* () {
            const path = yield* Path.Path;
            const { identify } = yield* AdobeInstallation.make({ registry: path.join(yield* temporaryFolder({}), 'hdpim.db') });
            const products = yield* identify([makeInstallation(DRAWING.InstallDir)]);
            assert.deepStrictEqual(products.map(Struct.pick(['product', 'channel', 'build'])), [unregisteredProduct]);
        }, Effect.provide(layer)),
    );

    it.effect.each([
        { later: 'a newer release', earlier: 'a beta', codes: ['ILST', 'ILSTBETA'], fields: [{ version: Option.some('31.0.0') }, { version: Option.some('30.0.0') }] },
        { later: 'version 26.3', earlier: 'version 26.10', codes: [], fields: [{ version: Option.some('26.3') }, { version: Option.some('26.10') }] },
        { later: 'an unknown version', earlier: 'version 26.3', codes: [], fields: [{ version: Option.none() }, { version: Option.some('26.3') }] },
        { later: 'build 400', earlier: 'build 3749', codes: [], fields: [{ build: Option.some('28.2.0.400') }, { build: Option.some('28.2.0.3749') }] },
        { later: 'a product named Painting', earlier: 'one named Drawing', codes: ['AEFT', 'PHSP'], fields: [{ name: 'Painting' }, { name: 'Drawing' }] },
    ] as const)(
        'lists $earlier before $later',
        Effect.fnUntraced(function* ({ codes, fields: [later, earlier] }) {
            const installations = [makeInstallation(PAINTING.InstallDir, later), makeInstallation(DRAWING.InstallDir, earlier)];
            const products = yield* listProducts(
                codes.map((code, index) => ({ code, properties: { ...(index === 0 ? PAINTING : DRAWING), BuildVersion: '' } })),
                installations,
            );
            assert.deepStrictEqual(
                products.map(({ url }) => url.pathname),
                installations.toReversed().map(({ url }) => url.pathname),
            );
        }),
    );
});

describe('AdobeInstallation.VersionOrder', () => {
    const positional = Order.mapInput(Order.Number, (segments: readonly number[]) => segments.reduce((value, segment) => value * 1000 + segment, 0) * 1000 ** (4 - segments.length));

    it.prop('orders versions as base 1000 numbers with segments for digits', { left: Version, right: Version }, ({ left, right }) => {
        assert.strictEqual(AdobeInstallation.VersionOrder(left.join('.'), right.join('.')), positional(left, right));
    });

    it('treats missing segments as zero', () => {
        assert.strictEqual(AdobeInstallation.VersionOrder('1.0', '1.0.0'), 0);
    });
});

describe('AdobeInstallation.settings', () => {
    it.effect.each([
        { bundle: 'Adobe Sketch [Lab]', channel: Option.some('beta' as const), expected: [BETA] },
        { bundle: 'Adobe Sketch [Lab]', channel: Option.some('release' as const), expected: [RELEASE] },
        { bundle: 'Adobe Sketch [Lab]', channel: Option.none(), expected: [RELEASE] },
        { bundle: 'Adobe Paint [Lab] (Beta)', channel: Option.none(), expected: [BUNDLE_BETA] },
        { bundle: 'Adobe Drawing', channel: Option.some('beta' as const), expected: [] },
    ])(
        'finds settings under $bundle for $channel without treating a nested Beta as a channel',
        Effect.fnUntraced(function* ({ bundle, channel, expected }) {
            const path = yield* Path.Path;
            const library = yield* temporaryFolder(Record.fromIterableWith(SETTINGS, (file) => [`Preferences/${file}`, '{}']));
            const { settings } = yield* AdobeInstallation.make({ library });
            const entries = yield* settings({ url: pathToFileURL(`/Applications/${bundle}.app/`), channel }, '**/.runConfig');
            assert.deepStrictEqual(
                entries.map((file) => path.relative(path.join(library, 'Preferences'), file)),
                expected,
            );
        }, Effect.provide(layer)),
    );
});

describe('AdobeInstallation.tools', () => {
    it.effect.each([
        {
            urlSchemes: Option.some(['adbps', 'adobe+phxs', 'adbps+beta']),
            expected: [
                ['paintbrushTool', { label: 'Brush Tool', help: 'https://helpx.adobe.com/photoshop/using/tool-techniques/brush-tool.html' }],
                ['rulerTool', { label: 'Ruler Tool' }],
                ['zoomTool', { label: 'Zoom Tool' }],
            ],
        },
        { urlSchemes: Option.some(['adobe+phxs']), locale: 'fa', expected: [['paintbrushTool', { label: 'ابزار قلم‌مو' }]] },
        { urlSchemes: Option.some(['adbai', 'ADOBE+ILST']), expected: [['Adobe Brush Tool', { label: 'Paintbrush Tool', help: 'https://helpx.adobe.com/illustrator/using/tool-techniques/paintbrush-tool.html' }]] },
        { urlSchemes: Option.some(['adbid']), expected: [] },
        { urlSchemes: Option.none(), expected: [] },
    ])(
        'lists the tools the application that opens $urlSchemes ships in locale $locale',
        Effect.fnUntraced(function* ({ urlSchemes, locale, expected }) {
            const [{ tools }, url] = yield* Effect.all([AdobeInstallation.make(), installCatalogs]);
            assert.sameDeepMembers<unknown>([...(yield* tools({ ...UNVERSIONED, url, urlSchemes }, { locale })).tools], expected);
        }, Effect.provide(layer)),
    );

    it.effect(
        'joins what settings state of a tool to what the application ships of it, the first of two shortcuts kept',
        Effect.fnUntraced(function* () {
            const [{ tools }, url] = yield* Effect.all([AdobeInstallation.make(), installCatalogs]);
            const overrides = [
                ['Adobe Brush Tool', { shortcut: { key: 'b', modifiers: [] } }],
                ['Adobe Brush Tool', { shortcut: { key: 'x', modifiers: ['shift'] } }],
                ['Adobe Lens Tool', { label: 'Lens Tool' }],
            ] as const;
            assert.sameDeepMembers<unknown>(
                [...(yield* tools({ ...UNVERSIONED, url, urlSchemes: Option.some(['adobe+ilst']) }, { overrides })).tools],
                [
                    ['Adobe Brush Tool', { label: 'Paintbrush Tool', help: 'https://helpx.adobe.com/illustrator/using/tool-techniques/paintbrush-tool.html', shortcut: { key: 'b', modifiers: [] } }],
                    ['Adobe Lens Tool', { label: 'Lens Tool' }],
                ],
            );
        }, Effect.provide(layer)),
    );

    it.effect(
        'reads what a release ships once, what settings state at each call, and an updated release anew',
        Effect.fnUntraced(function* () {
            const [{ tools }, url, files, path] = yield* Effect.all([AdobeInstallation.make(), installCatalogs, FileSystem.FileSystem, Path.Path]);
            const readShortcuts = (build: string, key: 'b' | 'x') =>
                Effect.map(tools({ url, urlSchemes: Option.some(['adobe+ilst']), version: Option.some('31.0'), build: Option.some(build) }, { overrides: [['Adobe Brush Tool', { shortcut: { key, modifiers: [] } }]] }), (result) =>
                    [...result.tools.pipe(HashMap.values)].map(({ label, shortcut }) => [label, shortcut?.key]),
                );
            assert.deepStrictEqual(yield* readShortcuts('31.0.1', 'b'), [['Paintbrush Tool', 'b']]);
            const renamed = yield* Schema.encodeEffect(Json)({ meta: { host: 'ilst' }, items: [{ name: 'Ink Brush Tool', itemId: 'Adobe Brush Tool', context: { trigger: 'tool_technique' } }] });
            yield* files.writeFileString(path.join(path.dirname(yield* path.fromFileUrl(url)), UNIFIED_PANEL, 'en', '1', 'curatedContent.json'), renamed);
            assert.deepStrictEqual(yield* readShortcuts('31.0.1', 'x'), [['Paintbrush Tool', 'x']]);
            assert.deepStrictEqual(yield* readShortcuts('31.0.2', 'x'), [['Ink Brush Tool', 'x']]);
        }, Effect.provide(layer)),
    );
});

describe('AdobeInstallation.logs', () => {
    it.effect.each([
        { version: '27.11', expected: 'Adobe Photoshop/27.11' },
        { version: '27.10', expected: 'Adobe Photoshop' },
    ])(
        'reads the longest whole-word folder of the application name, inside its version folder when one exists: $expected',
        Effect.fnUntraced(function* ({ version, expected }) {
            const { logs, urlOf } = yield* readLogs({ name: 'Adobe Photoshop 2026', version: '27.11.3' }, ['Adobe', 'Photoshop', 'Adobe Photos', 'Adobe Photoshop Legacy', '---', `Adobe Photoshop/${version}`]);
            assert.deepStrictEqual(logs, Option.some({ url: urlOf(expected), glob: 'UXPLogs_*.log' }));
        }),
    );

    it.effect.each([
        { partition: 'no log folder', folders: [] },
        { partition: 'no whole-word match', folders: ['Adobe', 'Photoshop', 'Adobe AfterEffects', '---'] },
    ])(
        'finds no logs for $partition',
        Effect.fnUntraced(function* ({ folders }) {
            const { logs } = yield* readLogs({ name: 'AdobeIllustrator', version: '29.2.0' }, folders);
            assert.deepStrictEqual(logs, Option.none());
        }),
    );
});

describe('AdobeInstallation.dictionary', () => {
    it.effect(
        'reads the scripting dictionary of the newest release of one application, and names it where none is installed',
        Effect.fnUntraced(function* () {
            const dictionaries = yield* temporaryFolder({ 'Sketch 2026/omv.xml': '<older />', 'Sketch 2027/omv.xml': '<newest />', 'Studio 2030/omv.xml': '<other />', 'CommonFiles/javascript.xml': '<shared />' });
            const { dictionary } = yield* AdobeInstallation.make({ dictionaries });
            assert.strictEqual(yield* dictionary('Sketch'), '<newest />');
            assert.include((yield* Effect.flip(dictionary('Drawing'))).message, 'Drawing');
        }, Effect.provide(layer)),
    );
});
