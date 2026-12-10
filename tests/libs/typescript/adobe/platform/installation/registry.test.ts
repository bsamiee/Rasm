import { DatabaseSync } from 'node:sqlite';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ProductRegistry } from '@rasm/adobe-installation/product-registry';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Effect, FileSystem, Option, Order, Path, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REGISTRY = [
    ['PHSPBETA', '28.2', 'InstallDir', '/Applications/Adobe Photoshop (Beta)/'],
    ['PHSPBETA', '28.2', 'AppLaunch', '[INSTALLDIR]/Adobe Photoshop (Beta).app/Contents/MacOS/Adobe Photoshop 2027'],
    ['PHSPBETA', '28.2', 'BuildVersion', '28.2.0.3749'],
    ['PHSPBETA', '28.2-old', 'InstallDir', '/Applications/Adobe Photoshop (Beta Old)'],
    ['PHSPBETA', '28.2-old', 'AppLaunch', '[InstallDir]/Adobe Photoshop (Beta).app/Contents/MacOS/Adobe Photoshop 2027'],
    ['PHSPBETA', '28.2-old', 'BuildVersion', '28.2.0.400'],
    ['ILSTBETA', '30.0', 'InstallDir', '/Applications/Adobe Illustrator (Beta)'],
    ['ILSTBETA', '30.0', 'AppLaunch', '[InstallDir]/Adobe Illustrator.app/Contents/MacOS/Adobe Illustrator'],
    ['ILSTBETA', '30.0', 'BuildVersion', '30.0.0.12'],
    ['ILST', '31.0', 'InstallDir', '/Applications/Adobe Illustrator 2027'],
    ['ILST', '31.0', 'AppLaunch', '[InstallDir]/Adobe Illustrator.app/Contents/MacOS/Adobe Illustrator'],
    ['ILST', '31.0', 'BuildVersion', ''],
    ['BETA', '1.0', 'InstallDir', '/Applications/Adobe Beta Tool'],
    ['BETA', '1.0', 'AppLaunch', '[InstallDir]/Adobe Beta Tool.app/Contents/MacOS/BetaTool'],
    ['BETA', '1.0', 'BuildVersion', '1.0.0.5'],
    ['ACR', '19.0', 'InstallDir', '/Library/Application Support/Adobe'],
    ['ACR', '19.0', 'AppLaunch', ''],
    ['ACR', '19.0', 'BuildVersion', '19.0.0.544'],
] as const;

const OFFERED = [
    ['/Applications/Adobe Illustrator 2027/Adobe Illustrator.app', 'Adobe Illustrator', 'Adobe Illustrator 2027', 'com.adobe.illustrator', '31.0.0', '31.0.fallback', undefined],
    ['/Applications/Adobe Photoshop (Beta Old)/Adobe Photoshop (Beta).app', 'Adobe Photoshop 2027', 'Adobe Photoshop (Beta)', 'com.adobe.Photoshop', '28.2.0', undefined, ['adbps']],
    ['/Applications/Adobe Photoshop (Beta)/Adobe Photoshop (Beta).app', 'Adobe Photoshop 2027', 'Adobe Photoshop (Beta)', 'com.adobe.Photoshop', '28.2.0', undefined, ['adbps', 'adobe+phxs', 'adbps+beta']],
    ['/Applications/Adobe Illustrator (Beta)/Adobe Illustrator.app', 'Adobe Illustrator', 'Adobe Illustrator 2027 (Beta)', 'com.adobe.illustratorBeta', '30.0.0', undefined, ['adbai', 'adobe+ilst']],
    ['/Applications/Adobe Beta Tool/Adobe Beta Tool.app', 'BetaTool', 'Adobe Beta Tool', 'com.adobe.BetaTool', '1.0.0', undefined, undefined],
    ['/Applications/Adobe Acrobat DC/Adobe Acrobat.app', 'AdobeAcrobat', 'Adobe Acrobat', 'com.adobe.Acrobat.Pro', '26.3.0', undefined, undefined],
    ['/Volumes/Archive/Adobe Acrobat.app', 'AdobeAcrobat', 'Adobe Acrobat', 'com.adobe.Acrobat.Pro', '26.10.0', undefined, undefined],
    ['/Applications/Adobe Acrobat DC/Acrobat Uninstaller.app', 'Acrobat Uninstaller', 'Acrobat Uninstaller', 'com.adobe.Acrobat.Uninstaller', undefined, undefined, undefined],
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const VersionSegment = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 999 }));
const Version = Schema.NonEmptyArray(VersionSegment).check(Schema.isMaxLength(4));

// --- [OPERATIONS] ----------------------------------------------------------------------

const offered = OFFERED.map(([bundle, executable, name, identifier, version, build, schemes]) =>
    Installation.make({
        url: pathToFileURL(`${bundle}/`),
        executable: Option.some(pathToFileURL(`${bundle}/Contents/MacOS/${executable}`)),
        identifier,
        name,
        version: Option.fromUndefinedOr(version),
        build: Option.fromUndefinedOr(build),
        scriptable: Option.some(false),
        activationPolicy: 'regular',
        urlSchemes: Option.fromUndefinedOr(schemes),
        appIntents: Option.some([]),
    }),
);

const versionKey = (segments: readonly number[]) => segments.reduce((key, segment) => key * 1000 + segment, 0) * 1000 ** (4 - segments.length);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('ProductRegistry.fromInstallations', () => {
    it.effect.each([
        {
            registry: 'registry row prioritizing beta channel over higher release version, numeric build tiebreak, empty BuildVersion fallback, trailing-slash InstallDir, and bare BETA SAPCode as release',
            registered: true,
            expected: [
                ['/Volumes/Archive/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.10.0', undefined, undefined],
                ['/Applications/Adobe%20Acrobat%20DC/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.3.0', undefined, undefined],
                ['/Applications/Adobe%20Beta%20Tool/Adobe%20Beta%20Tool.app/', 'BETA', 'release', '1.0.0', '1.0.0.5', undefined],
                ['/Applications/Adobe%20Illustrator%20(Beta)/Adobe%20Illustrator.app/', 'ILST', 'beta', '30.0.0', '30.0.0.12', ['adbai', 'adobe+ilst']],
                ['/Applications/Adobe%20Illustrator%202027/Adobe%20Illustrator.app/', 'ILST', 'release', '31.0.0', '31.0.fallback', undefined],
                ['/Applications/Adobe%20Photoshop%20(Beta)/Adobe%20Photoshop%20(Beta).app/', 'PHSP', 'beta', '28.2.0', '28.2.0.3749', ['adbps', 'adobe+phxs', 'adbps+beta']],
                ['/Applications/Adobe%20Photoshop%20(Beta%20Old)/Adobe%20Photoshop%20(Beta).app/', 'PHSP', 'beta', '28.2.0', '28.2.0.400', ['adbps']],
            ],
        },
        {
            registry: 'no registry, each under its bundle identifier with no channel',
            registered: false,
            expected: [
                ['/Volumes/Archive/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.10.0', undefined, undefined],
                ['/Applications/Adobe%20Acrobat%20DC/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.3.0', undefined, undefined],
                ['/Applications/Adobe%20Beta%20Tool/Adobe%20Beta%20Tool.app/', 'com.adobe.BetaTool', undefined, '1.0.0', undefined, undefined],
                ['/Applications/Adobe%20Illustrator%202027/Adobe%20Illustrator.app/', 'com.adobe.illustrator', undefined, '31.0.0', '31.0.fallback', undefined],
                ['/Applications/Adobe%20Illustrator%20(Beta)/Adobe%20Illustrator.app/', 'com.adobe.illustratorBeta', undefined, '30.0.0', undefined, ['adbai', 'adobe+ilst']],
                ['/Applications/Adobe%20Photoshop%20(Beta%20Old)/Adobe%20Photoshop%20(Beta).app/', 'com.adobe.Photoshop', undefined, '28.2.0', undefined, ['adbps']],
                ['/Applications/Adobe%20Photoshop%20(Beta)/Adobe%20Photoshop%20(Beta).app/', 'com.adobe.Photoshop', undefined, '28.2.0', undefined, ['adbps', 'adobe+phxs', 'adbps+beta']],
            ],
        },
    ])(
        'joins each versioned installation to $registry',
        Effect.fnUntraced(function* ({ registered, expected }) {
            const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const file = path.join(yield* files.makeTempDirectoryScoped(), 'hdpim.db');
            const rows = yield* Schema.encodeEffect(Json)(REGISTRY);
            yield* Effect.when(
                Effect.sync(() => {
                    using database = new DatabaseSync(file);
                    database.exec('CREATE TABLE product_installation_info (SAPCode, ProductVersion, ProcessorFamily, Status, PRIMARY KEY (SAPCode, ProductVersion, ProcessorFamily)); CREATE TABLE product_installation_meta_info (SAPCode, ProductVersion, ProcessorFamily, Key, Value)');
                    database.prepare("INSERT OR IGNORE INTO product_installation_info SELECT value ->> 0, value ->> 1, '64Bit', 1 FROM json_each(?)").run(rows);
                    database.prepare("INSERT INTO product_installation_meta_info SELECT value ->> 0, value ->> 1, '64Bit', value ->> 2, value ->> 3 FROM json_each(?)").run(rows);
                }),
                Effect.succeed(registered),
            );
            const products = yield* Effect.provideService(ProductRegistry.fromInstallations(offered), ProductRegistry, file);
            assert.deepStrictEqual(
                products.map(({ url, product, channel, version, build, urlSchemes }) => [url.pathname, product, Option.getOrUndefined(channel), Option.getOrUndefined(version), Option.getOrUndefined(build), Option.getOrUndefined(urlSchemes)]),
                expected,
            );
        }, Effect.provide(layer)),
    );
});

describe('ProductRegistry.VersionOrder', () => {
    it.prop(
        'satisfies total order laws across variable-length numeric dotted versions',
        {
            a: Version,
            b: Version,
            c: Version,
        },
        ({ a, b, c }) => {
            const va = a.join('.');
            const vb = b.join('.');
            const vc = c.join('.');
            const ab = ProductRegistry.VersionOrder(va, vb);
            const ba = ProductRegistry.VersionOrder(vb, va);
            const bc = ProductRegistry.VersionOrder(vb, vc);
            const ac = ProductRegistry.VersionOrder(va, vc);
            assert.strictEqual(ab, Order.Number(versionKey(a), versionKey(b)));
            assert.strictEqual(ProductRegistry.VersionOrder(va, va), 0);
            assert.strictEqual(ab, ba === 0 ? 0 : -ba);
            assert.isTrue(!(ab <= 0 && bc <= 0) || ac <= 0);
        },
        { arbitrary: { runs: 100, seed: 42 } },
    );

    it('orders multi-digit numeric segments numerically and treats trailing zero segments as equal', () => {
        assert.strictEqual(ProductRegistry.VersionOrder('2.10', '2.2'), 1);
        assert.strictEqual(ProductRegistry.VersionOrder('2.2', '2.10'), -1);
        assert.strictEqual(ProductRegistry.VersionOrder('1.0', '1.0.0'), 0);
        assert.strictEqual(ProductRegistry.VersionOrder('1.0.0.0', '1'), 0);
    });
});
