import { homedir } from 'node:os';
import { platform } from 'node:process';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Array, Cause, Config, Context, Effect, FileSystem, Option, Path, Predicate, Record, Result, Schema, SemVer, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { applyEdits, modify } from 'jsonc-parser';
import { UxpManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const FOLDERS: Partial<Record<NodeJS.Platform, { readonly machine: readonly string[]; readonly user: (home: string) => Effect.Effect<string, Config.ConfigError, Path.Path> }>> = {
    darwin: { machine: ['/Library/Application Support/Adobe'], user: (home) => Path.Path.useSync((path) => path.join(home, 'Library', 'Application Support', 'Adobe')) },
    win32: { machine: [], user: () => Path.Path.use((path) => Config.map(Config.String('APPDATA'), (roaming) => path.join(roaming, 'Adobe'))) },
};

// --- [TYPES] ---------------------------------------------------------------------------

const PluginsInfo = Object.assign(
    Schema.fromJsonString(
        Schema.Struct({
            plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ pluginId: UxpManifest.fields.id, path: Schema.optionalKey(Schema.String), status: Schema.optionalKey(Schema.Literals(['enabled', 'disabled'])), hostMinVersion: Schema.optionalKey(Schema.String) }), [Schema.Record(Schema.String, Schema.Unknown)])),
        }),
    ),
    { file: (app: UxpManifest['host']['app']) => ['UXP', 'PluginsInfo', 'v1', `${app}.json`] as const },
);

const Machine = Context.Reference<{ readonly platform: NodeJS.Platform; readonly home: string }>('@rasm/uxp/package.node/Machine', { defaultValue: () => ({ platform, home: homedir() }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const installId = Schema.decodeEffect(
    UxpManifest.fields.id.check(
        Schema.isPattern(/^[\w\-.]+$/v),
        Schema.makeFilter((id) => id !== '.' && id !== '..'),
    ),
);

const decodePluginsInfo = Schema.decodeEffect(PluginsInfo);

const folders = Effect.flatMap(Machine, ({ platform: system, home }) =>
    Effect.fromOption(Option.fromNullishOr(FOLDERS[system]), () => new Cause.NoSuchElementError(`${system} holds no Adobe folder, unlike ${Struct.keys(FOLDERS).join(' and ')}`)).pipe(Effect.flatMap(({ machine, user }) => Effect.map(user(home), (userFolder) => ({ machine, user: userFolder })))),
);

const adobeFolder = Effect.map(folders, Struct.get('user'));

const readRegistry = Effect.fnUntraced(function* (file: string) {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* Effect.catchReason(fs.readFileString(file), 'PlatformError', 'NotFound', () => Effect.succeed('{"plugins":[]}'));
    const { plugins } = yield* Effect.mapError(decodePluginsInfo(text), ObjectModelError.refused(`plugins array of ${file}`));
    return { text, plugins };
});

const UxpPackage = {
    Machine,
    adobeFolder,

    readUnpacked: Effect.fnUntraced(function* (files: readonly string[]) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        return yield* Effect.filterMapEffect(
            files.filter((file) => path.basename(file) === UxpManifest.file),
            (file) =>
                fs.readFileString(file).pipe(
                    Effect.flatMap(Schema.decodeEffect(UxpManifest.Package)),
                    Effect.bindTo('manifest'),
                    Effect.let('folder', () => path.dirname(file)),
                    Effect.result,
                ),
            { concurrency: 'unbounded' },
        ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`no ${UxpManifest.file} of a UXP plugin among ${files.length} files`)));
    }),

    planInstall: Effect.fnUntraced(function* ({ id: packageId, name, version, host }: typeof UxpManifest.Package.Type) {
        const [fs, path, root, id] = yield* Effect.all([FileSystem.FileSystem, Path.Path, adobeFolder, installId(packageId)]);
        const externalFolder = path.join(root, 'UXP', 'Plugins', 'External');
        const cep = path.join(root, 'CEP', 'extensions', id);
        const versionString = SemVer.format(version);
        const prefix = `${id}_`;
        const folderName = `${prefix}${versionString}`;
        const target = path.join(externalFolder, folderName);
        const isPackageFolder = (folder: string) => folder.startsWith(prefix) && Result.isSuccess(SemVer.parse(folder.slice(prefix.length)));
        const registryPrefix = `$localPlugins/${path.basename(externalFolder)}/`;
        const readExternal = fs.readDirectoryEntries(externalFolder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<FileSystem.DirectoryEntry>())));
        const [registries, external, legacyExtension] = yield* Effect.all(
            [
                Effect.forEach(
                    Struct.keys(UxpManifest.hosts).filter((app) => UxpManifest.hosts[app].pluginsInfo),
                    Effect.fnUntraced(function* (app) {
                        const file = path.join(root, ...PluginsInfo.file(app));
                        const { text, plugins } = yield* readRegistry(file);
                        const hostEntry = Array.findFirst(host, (entry) => entry.app === app);
                        const matches = plugins.flatMap((plugin, index) => (plugin.pluginId === id ? [{ plugin, index }] : []));
                        const [first, ...duplicates] = matches;
                        const removals = Option.isNone(hostEntry) ? matches.filter(({ plugin: { path: location } }) => location?.startsWith(registryPrefix) && isPackageFolder(location.slice(registryPrefix.length))) : duplicates;
                        const prunedText = removals.reduceRight((source, { index }, position) => {
                            const edits = modify(source, ['plugins', index], undefined, {});
                            return applyEdits(source, plugins.length - index === removals.length - position ? edits.map(({ offset, length, content }) => ({ offset, length: source.slice(offset, offset + length).trimEnd().length, content })) : edits);
                        }, text);
                        const updatedText = hostEntry.pipe(
                            Option.map(({ minVersion }) => ({ ...first?.plugin, hostMinVersion: SemVer.format(minVersion), name: Predicate.isString(name) ? name : name.default, path: `${registryPrefix}${folderName}`, pluginId: id, status: first?.plugin.status ?? 'enabled', type: 'uxp', versionString })),
                            Option.filter((row) => !Record.toEntries(row).every(([key, value]) => Object.is(first?.plugin[key], value))),
                            Option.match({ onNone: () => prunedText, onSome: (row) => applyEdits(prunedText, modify(prunedText, ['plugins', first?.index ?? plugins.length], row, {})) }),
                        );
                        return updatedText === text ? [] : [{ file, text: updatedText }];
                    }),
                    { concurrency: 'unbounded' },
                ),
                readExternal,
                fs.lstat(cep).pipe(
                    Effect.filterOrFail(({ type }) => type === 'Directory'),
                    Effect.andThen(fs.stream(path.join(cep, 'CSXS', 'manifest.xml')).pipe(Stream.pipeThroughChannel(Xml.decode({ namespaces: 'strict' })), Stream.pipeThroughChannel(Xml.elements(['ExtensionManifest'])), Stream.runHead)),
                    Effect.map(Option.flatMap((entry) => Xml.attribute(entry, '', 'ExtensionBundleId'))),
                    Effect.map(Option.filter((bundle) => bundle === id)),
                    Effect.map(Option.map(() => cep)),
                    Effect.orElseSucceed(Option.none),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const earlier = external.flatMap(({ name: folder, type }) => (type === 'Directory' && folder !== folderName && isPackageFolder(folder) ? [path.join(externalFolder, folder)] : []));
        return { target, registries: registries.flat(), earlier: [...earlier, ...Option.toArray(legacyExtension)] };
    }),

    listInstalled: Effect.fnUntraced(function* (app: UxpManifest['host']['app']) {
        return yield* UxpManifest.hosts[app].pluginsInfo
            ? Effect.all([Path.Path, folders]).pipe(
                  Effect.flatMap(([path, { machine, user }]) => Effect.forEach([...machine, user], (root) => readRegistry(path.join(root, ...PluginsInfo.file(app))), { concurrency: 'unbounded' })),
                  Effect.map(Array.flatMap(Struct.get('plugins'))),
              )
            : Effect.succeed(Array.empty<(typeof PluginsInfo.Type)['plugins'][number]>());
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPackage };
