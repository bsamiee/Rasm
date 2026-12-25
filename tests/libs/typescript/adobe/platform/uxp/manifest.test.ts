import { assert, describe, it } from '@effect/vitest';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Predicate, Record, Result, Schema, SemVer } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const MANIFEST = { manifestVersion: 5, id: 'app.rasm.test', name: 'Test', version: '0.1.0', host: { app: 'PS', minVersion: '27.11.0' }, requiredPermissions: {} } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe(UxpManifest, () => {
    it.each([
        { icon: { width: 23, height: 23, species: ['toolbar'] }, accepted: true },
        { icon: { width: 24, height: 24, species: ['pluginList'] }, accepted: true },
        { icon: { width: 48, height: 48, species: ['generic'] }, accepted: true },
        { icon: { width: 24, height: 24, species: ['toolbar'] }, accepted: false },
        { icon: { width: 23, height: 23, species: ['toolbar', 'pluginList'] }, accepted: false },
        { icon: { width: 24, height: 23, species: ['generic'] }, accepted: false },
        { icon: { width: 0, height: 0, species: ['generic'] }, accepted: false },
    ])('accepts $accepted for icon $icon, as a panel icon is 23 pixels square and a plugin list icon 24', ({ icon, accepted }) => {
        assert.strictEqual(Result.isSuccess(Schema.decodeUnknownResult(UxpManifest)({ ...MANIFEST, entrypoints: [], icons: [{ path: 'icons/plugin.png', ...icon }] })), accepted);
    });

    it.each([
        { named: 'a name in several languages', stated: { name: { default: 'Tones', de: 'Töne' } } },
        { named: 'no permission', stated: { requiredPermissions: undefined } },
        { named: 'no entry point, as an add-on or a script host states none', stated: { entrypoints: undefined } },
        { named: 'an empty list of extensions to launch', stated: { requiredPermissions: { launchProcess: { schemes: ['https'], extensions: [] } } } },
        { named: 'a web view of local content alone', stated: { requiredPermissions: { webview: { allowLocalRendering: 'yes', enableMessageBridge: 'localOnly' } } } },
        { named: 'a web view turned off', stated: { requiredPermissions: { webview: { allow: 'no' } } } },
        { named: 'every CSS addition', stated: { featureFlags: { CSSNextSupport: true } } },
        { named: 'one CSS addition', stated: { featureFlags: { CSSNextSupport: ['boxShadow'] } } },
    ])('reads a manifest with $named, as Adobe documents it, and writes it back as it was', ({ stated }) => {
        const written = Record.filter<string, unknown>({ ...MANIFEST, entrypoints: [], ...stated }, Predicate.isNotUndefined);
        const read = Schema.decodeUnknownSync(UxpManifest)(written);
        assert.deepStrictEqual<unknown>(Schema.encodeSync(UxpManifest)(read), { requiredPermissions: {}, entrypoints: [], ...written });
    });

    it.each([
        { named: 'manifest 4 single host', manifestVersion: 4, host: { app: 'PS', minVersion: '26.1.0' }, expected: [['PS', '26.1.0']] },
        {
            named: 'manifest 5 host list',
            manifestVersion: 5,
            host: [
                { app: 'ID', minVersion: '20.5.1' },
                { app: 'AI', minVersion: '29.2.0' },
            ],
            expected: [
                ['ID', '20.5.1'],
                ['AI', '29.2.0'],
            ],
        },
    ])('normalizes $named for installation', ({ manifestVersion, host, expected }) => {
        const manifest = Schema.decodeSync(UxpManifest.Package)(Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))({ ...MANIFEST, manifestVersion, host }));
        assert.deepStrictEqual(
            manifest.host.map(({ app, minVersion }) => [app, SemVer.format(minVersion)]),
            expected,
        );
    });

    it.each([
        { named: 'an addon under version 5', stated: { manifestVersion: 5, requiredPermissions: { enableAddon: true }, addon: { name: 'Typesetting' } }, accepted: false },
        { named: 'an addon without its permission', stated: { manifestVersion: 6, addon: { name: 'Typesetting' } }, accepted: false },
        { named: 'an addon whose permission is off', stated: { manifestVersion: 6, requiredPermissions: { enableAddon: false }, addon: { name: 'Typesetting' } }, accepted: false },
        { named: 'an addon under version 6 with its permission', stated: { manifestVersion: 6, requiredPermissions: { enableAddon: true }, addon: { name: 'Typesetting' } }, accepted: true },
        { named: 'a version with build metadata', stated: { version: '1.2.3+build.7' }, accepted: false },
        { named: 'a prerelease host floor', stated: { host: { app: 'PS', minVersion: '26.0.0-rc.1' } }, accepted: false },
    ])('accepts $accepted for $named', ({ stated, accepted }) => {
        assert.strictEqual(Result.isSuccess(Schema.decodeUnknownResult(UxpManifest)({ ...MANIFEST, entrypoints: [], ...stated })), accepted);
    });
});
