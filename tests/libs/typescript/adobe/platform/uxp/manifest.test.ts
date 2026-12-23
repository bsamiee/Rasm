import { assert, describe, it } from '@effect/vitest';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Result, Schema, SemVer } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ADOBE = { toolbar: 23, pluginList: 24 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Side = Schema.Union([Schema.Literals([ADOBE.toolbar, ADOBE.pluginList]), Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 64 }))]);

// --- [FIXTURES] ------------------------------------------------------------------------

const STATED = { manifestVersion: 5, id: 'app.rasm.test', name: 'Test', version: '0.1.0', host: { app: 'PS', minVersion: '27.11.0' }, requiredPermissions: {} } as const;
const ADDON = { addon: { name: 'Typesetting' } } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe(UxpManifest, () => {
    it('refuses a square generic icon whose side is zero', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(UxpManifest)({ ...STATED, entrypoints: [], icons: [{ width: 0, height: 0, path: 'icons/plugin.png', species: ['generic'] }] })));
    });

    it.prop(
        'accepts icon exactly when square and every species it lists takes its side',
        { width: Side, delta: Schema.Literals([0, 1]), species: Schema.NonEmptyArray(Schema.Literals(['generic', 'toolbar', 'pluginList'])) },
        ({ width, delta, species }) => {
            const height = width + delta;
            const decoded = Schema.decodeResult(UxpManifest)({ ...STATED, entrypoints: [], icons: [{ width, height, path: 'icons/plugin.png', species }] });
            assert.strictEqual(Result.isSuccess(decoded), width === height && species.every((kind) => kind === 'generic' || width === ADOBE[kind]));
        },
        { arbitrary: { seed: 2026 } },
    );

    it('refuses a version holding build metadata', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(UxpManifest)({ ...STATED, version: '1.2.3+build.7', entrypoints: [] })));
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
        const manifest = Schema.decodeSync(UxpManifest.Package)(Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))({ ...STATED, manifestVersion, host }));
        assert.deepStrictEqual(
            manifest.host.map(({ app, minVersion }) => [app, SemVer.format(minVersion)]),
            expected,
        );
    });

    it('refuses a package host whose minimum version is a prerelease', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(UxpManifest.Package)(Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))({ ...STATED, host: { app: 'PS', minVersion: '26.0.0-rc.1' } }))));
    });

    it.each([
        { named: 'addon under manifest version 5 with enableAddon', manifestVersion: 5, requiredPermissions: { enableAddon: true }, addon: ADDON, accepted: false },
        { named: 'addon under manifest version 6 stating no enableAddon', manifestVersion: 6, requiredPermissions: {}, addon: ADDON, accepted: false },
        { named: 'addon under manifest version 6 with enableAddon disabled', manifestVersion: 6, requiredPermissions: { enableAddon: false }, addon: ADDON, accepted: false },
        { named: 'addon under manifest version 6 with enableAddon', manifestVersion: 6, requiredPermissions: { enableAddon: true }, addon: ADDON, accepted: true },
    ] as const)('decides $named as accepted $accepted', ({ manifestVersion, requiredPermissions, addon, accepted }) => {
        const decoded = Schema.decodeResult(UxpManifest)({ ...STATED, manifestVersion, entrypoints: [], requiredPermissions, ...addon });
        assert.strictEqual(Result.isSuccess(decoded), accepted);
    });
});
