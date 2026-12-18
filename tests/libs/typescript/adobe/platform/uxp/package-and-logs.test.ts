import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { ObjectModelError } from '@rasm/object-model/errors';
import { findUxpLogs } from '@rasm/uxp/logs.node';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { ByteSize, Effect, FileSystem, Option, Path, Record, Schema, Stream, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACHINE = { platform: 'darwin', home: '/Users/fixture' } as const;
const ADOBE = join(MACHINE.home, 'Library', 'Application Support', 'Adobe');
const REGISTRY = join(ADOBE, 'UXP', 'PluginsInfo', 'v1');
const EXTERNAL = join(ADOBE, 'UXP', 'Plugins', 'External');
const LOGS = join(MACHINE.home, 'Library', 'Logs', 'Adobe');
const ID = 'app.rasm.fixture';
const MANIFEST = '{"manifestVersion":4,"id":"app.rasm.fixture","name":"Fixture","version":"2.3.4","host":[{"app":"PS","minVersion":"26.1.0"},{"app":"PS","minVersion":"28.0.0"},{"app":"ID","minVersion":"20.0.0"},{"app":"AI","minVersion":"29.0.0"}]}';
const LEGACY = join(ADOBE, 'CEP', 'extensions', ID);
const DIRECTORY = { ...Struct.Record(['mtime', 'atime', 'birthtime', 'ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks'], Option.none()), type: 'Directory', dev: 0n, mode: 0o755, size: ByteSize.bytes(0) } satisfies FileSystem.File.Info;

// --- [OPERATIONS] ----------------------------------------------------------------------

const filesystem = (files: Record.ReadonlyRecord<string, string>, directories: Record.ReadonlyRecord<string, readonly string[]> = {}) => {
    const missing = FileSystem.makeNoop({});
    const read = (file: string) => Record.get(files, file).pipe(Option.match({ onSome: Effect.succeed, onNone: () => missing.readFileString(file) }));
    return FileSystem.makeNoop({
        readFileString: read,
        stream: (file) => Stream.fromEffect(read(file)).pipe(Stream.encodeText),
        lstat: (folder) => (Record.has(directories, folder) ? Effect.succeed(DIRECTORY) : missing.lstat(folder)),
        readDirectory: (folder) => Record.get(directories, folder).pipe(Option.match({ onSome: (entries) => Effect.succeed([...entries]), onNone: () => missing.readDirectory(folder) })),
        readDirectoryEntries: (folder) => Record.get(directories, folder).pipe(Option.match({ onSome: (entries) => Effect.succeed(entries.map((name) => ({ name, type: 'Directory' as const }))), onNone: () => missing.readDirectoryEntries(folder) })),
        exists: (file) => Effect.succeed(Record.has(files, file) || Record.has(directories, file)),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('UXP install plan and installed registries', () => {
    it.effect(
        'updates the supported registries, preserving disabled status and foreign folders',
        Effect.fnUntraced(function* () {
            const ps = join(REGISTRY, 'PS.json');
            const id = join(REGISTRY, 'ID.json');
            const registry = '{\n  "revision": 7,\n  "plugins": [\n    {"pluginId":"other","status":"disabled"},\n    {"pluginId":"app.rasm.fixture","path":"$localPlugins/External/old-location","status":"disabled","vendor":"Example"}\n  ]\n}\n';
            const manifest = yield* Schema.decodeEffect(UxpManifest.Package)(MANIFEST);
            const plan = yield* UxpPackage.planInstall(manifest).pipe(Effect.provideService(FileSystem.FileSystem, filesystem({ [ps]: registry }, { [EXTERNAL]: [`${ID}_1.2.3`, `${ID}_2.3.4`, `${ID}-extra_1.0.0`, 'old-location'] })), Effect.provideService(UxpPackage.Machine, MACHINE), Effect.provide(Path.layer));
            assert.strictEqual(plan.target, join(EXTERNAL, 'app.rasm.fixture_2.3.4'));
            assert.deepStrictEqual(plan.earlier, [join(EXTERNAL, `${ID}_1.2.3`)]);
            assert.sameMembers(
                plan.registries.map(({ file }) => file),
                [ps, id],
            );

            const decoded = yield* Effect.forEach(plan.registries, ({ file, text }) => Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown))(text).pipe(Effect.map((value) => [file, value] as const)));
            const photoshop = plan.registries.find(({ file }) => file === ps);
            assert.isDefined(photoshop);
            assert.include(photoshop.text, '{\n  "revision": 7,\n  "plugins": [\n    {"pluginId":"other","status":"disabled"},\n    ');
            assert.match(photoshop.text, /\n {2}\]\n\}\n$/v);
            assert.deepStrictEqual(Record.fromEntries(decoded), {
                [ps]: {
                    revision: 7,
                    plugins: [
                        { pluginId: 'other', status: 'disabled' },
                        { pluginId: ID, name: 'Fixture', path: '$localPlugins/External/app.rasm.fixture_2.3.4', status: 'disabled', type: 'uxp', hostMinVersion: '26.1.0', versionString: '2.3.4', vendor: 'Example' },
                    ],
                },
                [id]: { plugins: [{ pluginId: ID, name: 'Fixture', path: '$localPlugins/External/app.rasm.fixture_2.3.4', status: 'enabled', type: 'uxp', hostMinVersion: '20.0.0', versionString: '2.3.4' }] },
            });
        }),
    );

    it.effect.each([
        { bundle: ID, retired: [LEGACY] },
        { bundle: `${ID}-other`, retired: [] },
    ])(
        'deduplicates prior folders and checks ownership of the legacy extension $bundle',
        Effect.fnUntraced(function* ({ bundle, retired }) {
            const manifest = yield* Schema.decodeEffect(UxpManifest.Package)(MANIFEST);
            const old = join(EXTERNAL, 'app.rasm.fixture_1.2.3');
            const registry = yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Json))({ plugins: [{ pluginId: ID, path: old }] });
            const files = { [join(REGISTRY, 'PS.json')]: registry, [join(REGISTRY, 'ID.json')]: registry, [join(LEGACY, 'CSXS', 'manifest.xml')]: `<ExtensionManifest ExtensionBundleId="${bundle}" />` };
            const { earlier } = yield* UxpPackage.planInstall(manifest).pipe(Effect.provideService(FileSystem.FileSystem, filesystem(files, { [EXTERNAL]: [`${ID}_1.2.3`], [LEGACY]: [] })), Effect.provideService(UxpPackage.Machine, MACHINE), Effect.provide(Path.layer));
            assert.deepStrictEqual(earlier, [old, ...retired]);
        }),
    );

    it.effect(
        'reads machine and per-user registrations including disabled rows and vendor fields',
        Effect.fnUntraced(function* () {
            const machine = { pluginId: 'machine.fixture', status: 'enabled', path: '/machine', hostMinVersion: '26.0.0' } as const;
            const user = { pluginId: 'user.fixture', status: 'disabled', path: '$localPlugins/External/user', vendor: 'Example' } as const;
            const entries = yield* UxpPackage.listInstalled('PS').pipe(
                Effect.provideService(
                    FileSystem.FileSystem,
                    filesystem({ '/Library/Application Support/Adobe/UXP/PluginsInfo/v1/PS.json': yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Json))({ plugins: [machine] }), [join(REGISTRY, 'PS.json')]: yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Json))({ plugins: [user] }) }),
                ),
                Effect.provideService(UxpPackage.Machine, MACHINE),
                Effect.provide(Path.layer),
            );
            assert.sameDeepMembers(entries, [machine, user]);
        }),
    );

    it.effect(
        'does not consult a registry for Illustrator even if one exists',
        Effect.fnUntraced(function* () {
            const entries = yield* UxpPackage.listInstalled('AI').pipe(Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString: (path) => Effect.die(new Error(`Unexpected registry read: ${path}`)) })), Effect.provide(Path.layer));
            assert.deepStrictEqual(entries, []);
        }),
    );

    it.effect(
        'refuses an invalid plugins array instead of treating it as an empty registry',
        Effect.fnUntraced(function* () {
            const file = join(REGISTRY, 'PS.json');
            const failure = yield* Effect.flip(UxpPackage.listInstalled('PS').pipe(Effect.provideService(FileSystem.FileSystem, filesystem({ [file]: '{"plugins":[{"pluginId":""}]}' })), Effect.provideService(UxpPackage.Machine, MACHINE), Effect.provide(Path.layer)));
            assertInstanceOf(failure, ObjectModelError);
            assert.deepStrictEqual([failure._tag, failure.reason, failure.subject], ['ObjectModelError', { _tag: 'Refused' }, `plugins array of ${file}`]);
        }),
    );
});

describe(findUxpLogs, () => {
    it.effect.each([
        { versionFolder: '27.11', expected: 'Adobe Photoshop/27.11' },
        { versionFolder: '27.10', expected: 'Adobe Photoshop' },
    ])(
        'selects the longest whole-word folder and resolves the available version: $expected',
        Effect.fnUntraced(function* ({ versionFolder, expected }) {
            const directories = { [LOGS]: ['Adobe', 'Photoshop', 'Adobe Photoshop', 'Adobe Photos', 'Adobe Photoshop Legacy', '---'], [join(LOGS, 'Adobe Photoshop')]: [versionFolder], [join(LOGS, 'Adobe Photoshop', versionFolder)]: [] };
            const found = yield* findUxpLogs({ name: 'Adobe Photoshop 2026', version: Option.some('27.11.3') }).pipe(Effect.provideService(FileSystem.FileSystem, filesystem({}, directories)), Effect.provideService(UxpPackage.Machine, MACHINE));
            assert.deepStrictEqual(found, [{ url: pathToFileURL(join(LOGS, expected)), glob: 'UXPLogs_*.log' }]);
        }),
    );

    it.effect.each([
        { partition: 'missing log directory', directories: {} },
        { partition: 'no whole-word match', directories: { [LOGS]: ['Photoshop', 'Adobe AfterEffects', '---'] } },
    ])(
        'returns no glob for $partition',
        Effect.fnUntraced(function* ({ directories }) {
            const found = yield* findUxpLogs({ name: 'AdobeIllustrator', version: Option.some('29.2.0') }).pipe(Effect.provideService(FileSystem.FileSystem, filesystem({}, directories)), Effect.provideService(UxpPackage.Machine, MACHINE));
            assert.deepStrictEqual(found, []);
        }),
    );
});
