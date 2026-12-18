import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Effect, FileSystem, Option, Path, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ID = 'app.rasm.fixture';
const ADOBE = 'Library/Application Support/Adobe';
const REGISTRY = `${ADOBE}/UXP/PluginsInfo/v1`;
const EXTERNAL = `${ADOBE}/UXP/Plugins/External`;
const LEGACY = `${ADOBE}/CEP/extensions/${ID}`;
const MANIFEST = '{"manifestVersion":4,"id":"app.rasm.fixture","name":"Fixture","version":"2.3.4","host":[{"app":"PS","minVersion":"26.1.0"},{"app":"PS","minVersion":"28.0.0"},{"app":"ID","minVersion":"20.0.0"},{"app":"AI","minVersion":"29.0.0"}]}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Json);
const planned = Effect.fnUntraced(function* (home: Record.ReadonlyRecord<string, string>) {
    const [path, root] = yield* Effect.all([Path.Path, temporaryFolder(home)]);
    const manifest = yield* Schema.decodeEffect(UxpManifest.Package)(MANIFEST);
    const plan = yield* UxpPackage.planInstall(manifest).pipe(Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home: root }));
    return { plan, at: (relative: string) => path.join(root, relative) };
});
const listed = (app: UxpManifest['host']['app'], registries: Record.ReadonlyRecord<string, string>) => {
    const missing = FileSystem.makeNoop({});
    return UxpPackage.listInstalled(app).pipe(
        Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString: (file) => Record.get(registries, file).pipe(Option.match({ onSome: Effect.succeed, onNone: () => missing.readFileString(file) })) })),
        Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home: '/Users/fixture' }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer)('UxpPackage.planInstall', (suite) => {
    suite.effect(
        'writes a row into the registry of each host the package declares, keeping disabled status, vendor, foreign rows and the file layout',
        Effect.fnUntraced(function* () {
            const registry = '{\n  "revision": 7,\n  "plugins": [\n    {"pluginId":"other","status":"disabled"},\n    {"pluginId":"app.rasm.fixture","path":"$localPlugins/External/old-location","status":"disabled","vendor":"Example"}\n  ]\n}\n';
            const { plan, at } = yield* planned({ [`${REGISTRY}/PS.json`]: registry });
            const written = Record.fromEntries(plan.registries.map(({ file, text }) => [file, text]));
            assert.sameMembers(Record.keys(written), [at(`${REGISTRY}/PS.json`), at(`${REGISTRY}/ID.json`)]);
            const photoshop = written[at(`${REGISTRY}/PS.json`)] ?? '';
            assert.isTrue(photoshop.startsWith('{\n  "revision": 7,\n  "plugins": [\n    {"pluginId":"other","status":"disabled"},\n    ') && photoshop.endsWith('\n  ]\n}\n'));
            assert.deepStrictEqual(
                Record.map(written, (text) => Schema.decodeSync(Json)(text)),
                {
                    [at(`${REGISTRY}/PS.json`)]: {
                        revision: 7,
                        plugins: [
                            { pluginId: 'other', status: 'disabled' },
                            { pluginId: ID, name: 'Fixture', path: '$localPlugins/External/app.rasm.fixture_2.3.4', status: 'disabled', type: 'uxp', hostMinVersion: '26.1.0', versionString: '2.3.4', vendor: 'Example' },
                        ],
                    },
                    [at(`${REGISTRY}/ID.json`)]: { plugins: [{ pluginId: ID, name: 'Fixture', path: '$localPlugins/External/app.rasm.fixture_2.3.4', status: 'enabled', type: 'uxp', hostMinVersion: '20.0.0', versionString: '2.3.4' }] },
                },
            );
        }),
    );

    suite.effect(
        'installs into the versioned folder, retiring only folders of earlier versions of the same package',
        Effect.fnUntraced(function* () {
            const { plan, at } = yield* planned({ [`${EXTERNAL}/${ID}_1.2.3/manifest.json`]: MANIFEST, [`${EXTERNAL}/${ID}_2.3.4/manifest.json`]: MANIFEST, [`${EXTERNAL}/${ID}-extra_1.0.0/manifest.json`]: '{}', [`${EXTERNAL}/old-location/manifest.json`]: '{}', [`${EXTERNAL}/${ID}_1.0.0`]: '' });
            assert.strictEqual(plan.target, at(`${EXTERNAL}/${ID}_2.3.4`));
            assert.deepStrictEqual(plan.earlier, [at(`${EXTERNAL}/${ID}_1.2.3`)]);
        }),
    );

    suite.effect.each([
        { bundle: ID, owner: 'the package', retired: true },
        { bundle: `${ID}-other`, owner: 'another extension', retired: false },
    ])(
        'retires the legacy extension folder of the package id when $owner owns it: $retired',
        Effect.fnUntraced(function* ({ bundle, retired }) {
            const { plan, at } = yield* planned({ [`${LEGACY}/CSXS/manifest.xml`]: `<ExtensionManifest ExtensionBundleId="${bundle}" />` });
            assert.strictEqual(plan.earlier.includes(at(LEGACY)), retired);
        }),
    );
});

it.effect(
    'lists the machine and per-user registrations of a host, disabled rows and vendor fields included',
    Effect.fnUntraced(function* () {
        const machine = { pluginId: 'machine.fixture', status: 'enabled', path: '/machine', hostMinVersion: '26.0.0' } as const;
        const user = { pluginId: 'user.fixture', status: 'disabled', path: '$localPlugins/External/user', vendor: 'Example' } as const;
        const entries = yield* listed('PS', { [`/${REGISTRY}/PS.json`]: yield* Schema.encodeEffect(Json)({ plugins: [machine] }), [`/Users/fixture/${REGISTRY}/PS.json`]: yield* Schema.encodeEffect(Json)({ plugins: [user] }) });
        assert.sameDeepMembers(entries, [machine, user]);
    }, Effect.provide(layer)),
);

it.effect(
    'lists no registrations for a host that keeps no registry, reading no file',
    Effect.fnUntraced(function* () {
        const entries = yield* UxpPackage.listInstalled('AI').pipe(Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString: (file) => Effect.die(new Error(`read ${file}`)) })));
        assert.deepStrictEqual(entries, []);
    }, Effect.provide(layer)),
);

it.effect(
    'refuses a registry whose plugins array is invalid instead of reading it as empty',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(listed('PS', { [`/Users/fixture/${REGISTRY}/PS.json`]: '{"plugins":[{"pluginId":""}]}' }));
        assert.instanceOf(failure, ObjectModelError);
        assert.deepStrictEqual(failure.reason, { _tag: 'Refused' });
    }, Effect.provide(layer)),
);
