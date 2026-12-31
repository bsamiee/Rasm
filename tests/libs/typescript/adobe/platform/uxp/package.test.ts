import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Effect, FileSystem, Path, Record, Schema, SemVer, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ADOBE = 'Library/Application Support/Adobe';
const EXTERNAL = `${ADOBE}/UXP/Plugins/External`;

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeNames = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ plugins: Schema.Array(Schema.Struct({ name: Schema.String })) })));

const registryFile = (app: UxpManifest['host']['app']) => `${ADOBE}/UXP/PluginsInfo/v1/${app}.json`;

// --- [FIXTURES] ------------------------------------------------------------------------

const MANIFEST = '{"manifestVersion":4,"id":"app.rasm.fixture","name":"Fixture","version":"2.3.4","host":[{"app":"PS","minVersion":"26.1.0"},{"app":"PS","minVersion":"28.0.0"},{"app":"ID","minVersion":"20.0.0"},{"app":"AI","minVersion":"29.0.0"}]}';
const manifest = Schema.decodeSync(UxpManifest.Package)(MANIFEST);
const LEGACY = `${ADOBE}/CEP/extensions/${manifest.id}`;
const TARGET = `${manifest.id}_${SemVer.format(manifest.version)}`;

const listInstalled = (app: UxpManifest['host']['app'], user: string, system?: string) => {
    const machine = { platform: 'darwin', home: '/Users/fixture' } as const;
    const registry = registryFile(app);
    const registries = { [`${machine.home}/${registry}`]: user, [`/${registry}`]: system };
    const missing = FileSystem.makeNoop({});
    return UxpPackage.listInstalled(app).pipe(Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString: (file) => UndefinedOr.match(registries[file], { onDefined: Effect.succeed, onUndefined: () => missing.readFileString(file) }) })), Effect.provideService(UxpPackage.Machine, machine));
};

const planInstall = Effect.fnUntraced(function* (home: Record.ReadonlyRecord<string, string>) {
    const [path, root] = yield* Effect.all([Path.Path, temporaryFolder(home)]);
    const plan = yield* UxpPackage.planInstall(manifest).pipe(Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home: root }));
    return { plan, resolve: (relative: string) => path.join(root, relative) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('UxpPackage.planInstall', (suite) => {
    suite.effect(
        'writes a row into the registry of each host the package declares, keeping disabled status, vendor, foreign rows and the file layout',
        Effect.fnUntraced(function* () {
            const registry = `{\n  "revision": 7,\n  "plugins": [\n    {"pluginId":"other","status":"disabled"},\n    {"pluginId":"${manifest.id}","path":"$localPlugins/External/old-location","status":"disabled","vendor":"Example"},\n    {"pluginId":"${manifest.id}","status":"enabled","vendor":"Duplicate"}\n  ]\n}\n`;
            const photoshopFile = registryFile('PS');
            const { plan, resolve } = yield* planInstall({ [photoshopFile]: registry });
            const photoshop = plan.registries.find(({ file }) => file === resolve(photoshopFile))?.text ?? '';
            const installed = { pluginId: manifest.id, name: manifest.name, path: `$localPlugins/External/${TARGET}`, type: 'uxp', versionString: SemVer.format(manifest.version) };
            assert.isTrue(photoshop.startsWith('{\n  "revision": 7,\n  "plugins": [\n    {"pluginId":"other","status":"disabled"},\n    ') && photoshop.endsWith('\n  ]\n}\n'));
            assert.deepStrictEqual(Record.fromEntries(plan.registries.map(({ file, text }) => [file, Schema.decodeSync(Json)(text)])), {
                [resolve(photoshopFile)]: {
                    revision: 7,
                    plugins: [
                        { pluginId: 'other', status: 'disabled' },
                        { ...installed, status: 'disabled', hostMinVersion: '26.1.0', vendor: 'Example' },
                    ],
                },
                [resolve(registryFile('ID'))]: { plugins: [{ ...installed, status: 'enabled', hostMinVersion: '20.0.0' }] },
            });
        }),
    );

    suite.effect(
        'registers a plug-in with a name in several languages by its default one',
        Effect.fnUntraced(function* () {
            const home = yield* temporaryFolder({});
            const { registries } = yield* UxpPackage.planInstall({ ...manifest, name: { default: 'Tones', de: 'Töne' } }).pipe(Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home }));
            assert.deepStrictEqual(
                registries.map(({ text }) => decodeNames(text)),
                [{ plugins: [{ name: 'Tones' }] }, { plugins: [{ name: 'Tones' }] }],
            );
        }),
    );

    suite.effect(
        'installs into the versioned folder, retiring only folders of earlier versions of the same package',
        Effect.fnUntraced(function* () {
            const { id } = manifest;
            const target = `${EXTERNAL}/${TARGET}`;
            const earlier = `${EXTERNAL}/${id}_1.2.3`;
            const { plan, resolve } = yield* planInstall({ [`${earlier}/${UxpManifest.file}`]: MANIFEST, [`${target}/${UxpManifest.file}`]: MANIFEST, [`${EXTERNAL}/${id}-extra_1.0.0/${UxpManifest.file}`]: '{}', [`${EXTERNAL}/old-location/${UxpManifest.file}`]: '{}', [`${EXTERNAL}/${id}_1.0.0`]: '' });
            assert.strictEqual(plan.target, resolve(target));
            assert.deepStrictEqual(plan.earlier, [resolve(earlier)]);
        }),
    );

    suite.effect.each([
        { bundle: manifest.id, owner: 'the package', retired: true },
        { bundle: `${manifest.id}-other`, owner: 'another extension', retired: false },
    ])(
        'retires the legacy extension folder of the package id when $owner owns it: $retired',
        Effect.fnUntraced(function* ({ bundle, retired }) {
            const { plan, resolve } = yield* planInstall({ [`${LEGACY}/CSXS/manifest.xml`]: `<ExtensionManifest ExtensionBundleId="${bundle}" />` });
            assert.strictEqual(plan.earlier.includes(resolve(LEGACY)), retired);
        }),
    );
});

it.effect(
    'lists the machine and per-user registrations of a host, disabled rows and vendor fields included',
    Effect.fnUntraced(function* () {
        const machine = { pluginId: 'machine.fixture', status: 'enabled', path: '/machine', hostMinVersion: '26.0.0' } as const;
        const user = { pluginId: 'user.fixture', status: 'disabled', path: '$localPlugins/External/user', vendor: 'Example' } as const;
        const entries = yield* listInstalled('PS', yield* Schema.encodeEffect(Json)({ plugins: [user] }), yield* Schema.encodeEffect(Json)({ plugins: [machine] }));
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
        const failure = yield* Effect.flip(listInstalled('PS', '{"plugins":[{"pluginId":""}]}'));
        assert.instanceOf(failure, ObjectModelError);
        assert.deepStrictEqual(failure.reason, { _tag: 'Refused' });
    }, Effect.provide(layer)),
);
