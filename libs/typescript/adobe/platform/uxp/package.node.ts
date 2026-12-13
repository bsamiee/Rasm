import { homedir } from 'node:os';
import { platform } from 'node:process';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Array, Cause, Config, Effect, FileSystem, Option, Path, Result, Schema, SemVer, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { applyEdits, modify } from 'jsonc-parser';
import { UxpManifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADOBE: Partial<Record<NodeJS.Platform, Effect.Effect<string, Config.ConfigError, Path.Path>>> = {
    darwin: Path.Path.useSync((path) => path.join(homedir(), 'Library', 'Application Support', 'Adobe')),
    win32: Path.Path.use((path) => Config.map(Config.String('APPDATA'), (roaming) => path.join(roaming, 'Adobe'))),
};
const MACHINE: Partial<Record<NodeJS.Platform, string>> = { darwin: '/Library/Application Support/Adobe' };
const LOCAL_PLUGINS = '$localPlugins';

// --- [MODELS] --------------------------------------------------------------------------

const PluginsInfo = Object.assign(
    Schema.fromJsonString(
        Schema.Struct({
            plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ pluginId: UxpManifest.fields.id, path: Schema.optionalKey(Schema.String), status: Schema.optionalKey(Schema.Literals(['enabled', 'disabled'])), hostMinVersion: Schema.optionalKey(Schema.String) }), [Schema.Record(Schema.String, Schema.Unknown)])),
        }),
    ),
    { file: (app: UxpManifest['host']['app']) => ['UXP', 'PluginsInfo', 'v1', `${app}.json`] as const },
);
const installId = Schema.decodeEffect(
    UxpManifest.fields.id.check(
        Schema.isPattern(/^[\w.-]+$/u),
        Schema.makeFilter((id) => id !== '.' && id !== '..'),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const adobeFolder = Effect.flatten(Effect.fromOption(Option.fromNullishOr(ADOBE[platform]), () => new Cause.NoSuchElementError(`${platform} holds no per-user Adobe folder, unlike ${Struct.keys(ADOBE).join(' and ')}`)));
const readRegistry = Effect.fnUntraced(function* (file: string) {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* Effect.catchReason(fs.readFileString(file), 'PlatformError', 'NotFound', () => Effect.succeed('{"plugins":[]}'));
    const { plugins } = yield* Effect.mapError(Schema.decodeEffect(PluginsInfo)(text), ObjectModelError.refused(`plugins array of ${file}`));
    return { text, plugins };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpPackage = {
    archive: '.ccx',
    adobeFolder,
    planInstall: Effect.fnUntraced(function* ({ id: packageId, name, version, host }: typeof UxpManifest.Package.Type) {
        const [fs, path, root, id] = yield* Effect.all([FileSystem.FileSystem, Path.Path, adobeFolder, installId(packageId)]);
        const externalFolder = path.join(root, 'UXP', 'Plugins', 'External');
        const cep = path.join(root, 'CEP', 'extensions', id);
        const versionString = SemVer.format(version);
        const prefix = `${id}_`;
        const folderName = `${prefix}${versionString}`;
        const target = path.join(externalFolder, folderName);
        const isPackageFolder = (folder: string) => folder.startsWith(prefix) && Result.isSuccess(SemVer.parse(folder.slice(prefix.length)));
        const registryPrefix = `${LOCAL_PLUGINS}/External/`;
        const readExternal = fs.readDirectoryEntries(externalFolder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<FileSystem.DirectoryEntry>())));
        const [registries, folders, legacy] = yield* Effect.all(
            [
                Effect.forEach(
                    Struct.keys(UxpManifest.hosts).filter((app) => UxpManifest.hosts[app].pluginsInfo),
                    Effect.fnUntraced(function* (app) {
                        const file = path.join(root, ...PluginsInfo.file(app));
                        const { text, plugins } = yield* readRegistry(file);
                        const declared = host.find((entry) => entry.app === app);
                        const matches = plugins.flatMap((plugin, index) => (plugin.pluginId === id ? [{ plugin, index }] : []));
                        const [first, ...duplicates] = matches;
                        const removed = declared === undefined ? matches.filter(({ plugin: { path: location } }) => location?.startsWith(registryPrefix) && isPackageFolder(location.slice(registryPrefix.length))) : duplicates;
                        const remaining = removed.reduceRight((source, { index }) => applyEdits(source, modify(source, ['plugins', index], undefined, {})), text);
                        const previous = first?.plugin;
                        const row =
                            declared === undefined
                                ? undefined
                                : {
                                      ...previous,
                                      hostMinVersion: SemVer.format(declared.minVersion),
                                      name,
                                      path: `${registryPrefix}${folderName}`,
                                      pluginId: id,
                                      status: previous?.status ?? 'enabled',
                                      type: 'uxp',
                                      versionString,
                                  };
                        const updated = row === undefined || (previous !== undefined && Object.entries(row).every(([key, value]) => Object.is(previous[key], value))) ? remaining : applyEdits(remaining, modify(remaining, ['plugins', first?.index ?? plugins.length], row, {}));
                        return updated === text ? [] : [{ file, text: updated }];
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
        const earlier = folders.flatMap(({ name: folder, type }) => (type === 'Directory' && folder !== folderName && isPackageFolder(folder) ? [path.join(externalFolder, folder)] : []));
        return { target, registries: registries.flat(), earlier: [...earlier, ...Option.toArray(legacy)] };
    }),
    listInstalled: Effect.fnUntraced(function* (app: UxpManifest['host']['app']) {
        if (!UxpManifest.hosts[app].pluginsInfo) {
            return Array.empty<(typeof PluginsInfo.Type)['plugins'][number]>();
        }
        const [path, user] = yield* Effect.all([Path.Path, adobeFolder]);
        const files = [...Array.fromNullishOr(MACHINE[platform]), user].map((root) => path.join(root, ...PluginsInfo.file(app)));
        const registries = yield* Effect.forEach(files, readRegistry, { concurrency: 'unbounded' });
        return registries.flatMap(Struct.get('plugins'));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPackage };
