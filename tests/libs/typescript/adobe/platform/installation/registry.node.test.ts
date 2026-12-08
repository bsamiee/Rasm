import { DatabaseSync } from 'node:sqlite';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ProductRegistry } from '@rasm/adobe-installation/registry';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REGISTRY = [
    ['PHSPBETA', '28.2', 'InstallDir', '/Applications/Adobe Photoshop (Beta)'],
    ['PHSPBETA', '28.2', 'AppLaunch', '[INSTALLDIR]/Adobe Photoshop (Beta).app/Contents/MacOS/Adobe Photoshop 2027'],
    ['PHSPBETA', '28.2', 'BuildVersion', '28.2.0.3749'],
    ['ILSTBETA', '31.1', 'InstallDir', '/Applications/Adobe Illustrator (Beta)'],
    ['ILSTBETA', '31.1', 'AppLaunch', '[InstallDir]/Adobe Illustrator.app/Contents/MacOS/Adobe Illustrator'],
    ['ILSTBETA', '31.1', 'BuildVersion', '31.1.0.127'],
    ['ILST', '31.0', 'InstallDir', '/Applications/Adobe Illustrator 2027'],
    ['ILST', '31.0', 'AppLaunch', '[InstallDir]/Adobe Illustrator.app/Contents/MacOS/Adobe Illustrator'],
    ['ILST', '31.0', 'BuildVersion', '31.0.0.84'],
    ['ACR', '19.0', 'InstallDir', '/Library/Application Support/Adobe'],
    ['ACR', '19.0', 'AppLaunch', ''],
    ['ACR', '19.0', 'BuildVersion', '19.0.0.544'],
] as const;
const OFFERED = [
    ['/Applications/Adobe Illustrator 2027/Adobe Illustrator.app', 'Adobe Illustrator', 'Adobe Illustrator 2027', 'com.adobe.illustrator', '31.0.0', undefined],
    ['/Applications/Adobe Photoshop (Beta)/Adobe Photoshop (Beta).app', 'Adobe Photoshop 2027', 'Adobe Photoshop (Beta)', 'com.adobe.Photoshop', '28.2.0', ['adbps', 'adobe+phxs', 'adbps+beta']],
    ['/Applications/Adobe Illustrator (Beta)/Adobe Illustrator.app', 'Adobe Illustrator', 'Adobe Illustrator 2027 (Beta)', 'com.adobe.illustratorBeta', '31.1.0', ['adbai', 'adobe+ilst']],
    ['/Applications/Adobe Acrobat DC/Adobe Acrobat.app', 'AdobeAcrobat', 'Adobe Acrobat', 'com.adobe.Acrobat.Pro', '26.3.0', undefined],
    ['/Volumes/Archive/Adobe Acrobat.app', 'AdobeAcrobat', 'Adobe Acrobat', 'com.adobe.Acrobat.Pro', '26.10.0', undefined],
    ['/Applications/Adobe Acrobat DC/Acrobat Uninstaller.app', 'Acrobat Uninstaller', 'Acrobat Uninstaller', 'com.adobe.Acrobat.Uninstaller', undefined, undefined],
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const offered = OFFERED.map(([bundle, executable, name, identifier, version, schemes]) =>
    Installation.make({
        url: pathToFileURL(`${bundle}/`),
        executable: Option.some(pathToFileURL(`${bundle}/Contents/MacOS/${executable}`)),
        identifier,
        name,
        version: Option.fromUndefinedOr(version),
        scriptable: Option.some(false),
        activationPolicy: 'regular',
        urlSchemes: Option.fromUndefinedOr(schemes),
        appIntents: Option.some([]),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('ProductRegistry.fromInstallations', () => {
    it.effect.each([
        {
            registry: 'the registry row whose AppLaunch names its executable, a BETA code naming the Beta of its product',
            registered: true,
            expected: [
                ['/Volumes/Archive/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.10.0', undefined, undefined],
                ['/Applications/Adobe%20Acrobat%20DC/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.3.0', undefined, undefined],
                ['/Applications/Adobe%20Illustrator%20(Beta)/Adobe%20Illustrator.app/', 'ILST', 'beta', '31.1.0', '31.1.0.127', ['adbai', 'adobe+ilst']],
                ['/Applications/Adobe%20Illustrator%202027/Adobe%20Illustrator.app/', 'ILST', 'release', '31.0.0', '31.0.0.84', undefined],
                ['/Applications/Adobe%20Photoshop%20(Beta)/Adobe%20Photoshop%20(Beta).app/', 'PHSP', 'beta', '28.2.0', '28.2.0.3749', ['adbps', 'adobe+phxs', 'adbps+beta']],
            ],
        },
        {
            registry: 'no registry, each under its bundle identifier with no channel',
            registered: false,
            expected: [
                ['/Volumes/Archive/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.10.0', undefined, undefined],
                ['/Applications/Adobe%20Acrobat%20DC/Adobe%20Acrobat.app/', 'com.adobe.Acrobat.Pro', undefined, '26.3.0', undefined, undefined],
                ['/Applications/Adobe%20Illustrator%202027/Adobe%20Illustrator.app/', 'com.adobe.illustrator', undefined, '31.0.0', undefined, undefined],
                ['/Applications/Adobe%20Illustrator%20(Beta)/Adobe%20Illustrator.app/', 'com.adobe.illustratorBeta', undefined, '31.1.0', undefined, ['adbai', 'adobe+ilst']],
                ['/Applications/Adobe%20Photoshop%20(Beta)/Adobe%20Photoshop%20(Beta).app/', 'com.adobe.Photoshop', undefined, '28.2.0', undefined, ['adbps', 'adobe+phxs', 'adbps+beta']],
            ],
        },
    ])(
        'joins each versioned installation to $registry with the URL schemes its bundle declares, newest form of a product first',
        Effect.fnUntraced(function* ({ registered, expected }) {
            const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const file = path.join(yield* files.makeTempDirectoryScoped(), 'hdpim.db');
            const rows = yield* Schema.encodeEffect(Json)(REGISTRY);
            yield* Effect.when(
                Effect.sync(() => {
                    const database = new DatabaseSync(file);
                    database.exec('CREATE TABLE product_installation_info (SAPCode, ProductVersion, ProcessorFamily, Status, PRIMARY KEY (SAPCode, ProductVersion, ProcessorFamily)); CREATE TABLE product_installation_meta_info (SAPCode, ProductVersion, ProcessorFamily, Key, Value)');
                    database.prepare("INSERT OR IGNORE INTO product_installation_info SELECT value ->> 0, value ->> 1, '64Bit', 1 FROM json_each(?)").run(rows);
                    database.prepare("INSERT INTO product_installation_meta_info SELECT value ->> 0, value ->> 1, '64Bit', value ->> 2, value ->> 3 FROM json_each(?)").run(rows);
                    database.close();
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
