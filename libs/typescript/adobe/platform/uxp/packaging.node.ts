import { homedir } from 'node:os';
import { platform } from 'node:process';
import { HostError } from '@rasm/object-model/host-error';
import { Array, Cause, Config, Effect, FileSystem, Option, Path, Schema, SemVer, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { UxpManifest } from '#/manifest.shared';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADOBE: Partial<Record<NodeJS.Platform, Effect.Effect<string, Config.ConfigError, Path.Path>>> = {
    darwin: Path.Path.useSync((path) => path.join(homedir(), 'Library', 'Application Support', 'Adobe')),
    win32: Path.Path.use((path) => Config.map(Config.String('APPDATA'), (roaming) => path.join(roaming, 'Adobe'))),
};
const MACHINE: Partial<Record<NodeJS.Platform, string>> = { darwin: '/Library/Application Support/Adobe' };
const LOCAL_PLUGINS = '$localPlugins';
const UNLISTED = '{"plugins":[]}';

// --- [MODELS] --------------------------------------------------------------------------

const PluginsInfo = Object.assign(
    Schema.fromJsonString(
        Schema.Struct({
            plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ pluginId: UxpManifest.fields.id, path: Schema.optionalKey(Schema.String), status: Schema.optionalKey(Schema.Literals(['enabled', 'disabled'])), hostMinVersion: Schema.optionalKey(Schema.String) }), [Schema.Record(Schema.String, Schema.Unknown)])),
        }),
    ),
    { file: (app: UxpManifest['host']['app']) => ['UXP', 'PluginsInfo', 'v1', `${app}.json`] as const },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const adobeFolder = Effect.flatten(Effect.fromOption(Option.fromNullishOr(ADOBE[platform]), () => new Cause.NoSuchElementError(`${platform} holds no per-user Adobe folder`)));
const readRegistry = Effect.fnUntraced(function* (file: string) {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* Effect.catchReason(fs.readFileString(file), 'PlatformError', 'NotFound', () => Effect.succeed(UNLISTED));
    const { plugins } = yield* Effect.mapError(Schema.decodeEffect(PluginsInfo)(text), HostError.refused(`plugins array of ${file}`));
    return { text, plugins };
});
const planInstall = Effect.fnUntraced(function* ({ id, name, version, host }: typeof UxpManifest.Package.Type) {
    const [fs, path, root] = yield* Effect.all([FileSystem.FileSystem, Path.Path, adobeFolder]);
    const registryFile = path.join(root, ...PluginsInfo.file(host.app));
    const externalFolder = path.join(root, 'UXP', 'Plugins', 'External');
    const folderName = `${id}_${SemVer.format(version)}`;
    const readExternal = fs.readDirectory(externalFolder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const [registryState, folders] = yield* Effect.all([UxpManifest.hosts[host.app].pluginsInfo ? Effect.asSome(readRegistry(registryFile)) : Effect.succeedNone, readExternal], { concurrency: 'unbounded' });
    const target = path.join(externalFolder, folderName);
    const existing = Option.flatMap(registryState, ({ plugins }) => Array.findFirstWithIndex(plugins, ({ pluginId }) => pluginId === id));
    const registry = Option.map(registryState, ({ text, plugins }) => {
        const [previous, index] = Option.getOrElse(existing, () => [undefined, plugins.length] as const);
        const row = { ...previous, hostMinVersion: SemVer.format(host.minVersion), name, path: `${LOCAL_PLUGINS}/External/${folderName}`, pluginId: id, status: 'enabled', type: 'uxp', versionString: SemVer.format(version) };
        return { file: registryFile, text: applyEdits(text, modify(text, ['plugins', index], row, {})) };
    });
    const earlier = [...folders.filter((each) => each.startsWith(`${id}_`)).map((each) => path.join(externalFolder, each)), ...Option.toArray(existing.pipe(Option.flatMapNullishOr(([row]) => row.path?.replace(LOCAL_PLUGINS, () => path.dirname(externalFolder))))), path.join(root, 'CEP', 'extensions', id)];
    return { target, registry, earlier: Array.dedupe(earlier).filter((entryPath) => path.relative(entryPath, target) !== '') };
});
const listInstalled = Effect.fnUntraced(function* (app: UxpManifest['host']['app']) {
    if (!UxpManifest.hosts[app].pluginsInfo) {
        return Array.empty<(typeof PluginsInfo.Type)['plugins'][number]>();
    }
    const [path, user] = yield* Effect.all([Path.Path, adobeFolder]);
    const files = [...Array.fromNullishOr(MACHINE[platform]), user].map((root) => path.join(root, ...PluginsInfo.file(app)));
    const registries = yield* Effect.forEach(files, readRegistry, { concurrency: 'unbounded' });
    return registries.flatMap(Struct.get('plugins'));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpPackage = { archive: '.ccx', platforms: Struct.keys(ADOBE), adobeFolder, planInstall, listInstalled } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPackage };
