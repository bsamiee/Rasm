import { homedir } from 'node:os';
import { join } from 'node:path';
import { platform } from 'node:process';
import { HostError } from '@rasm/object-model/host-error';
import { Array, Cause, Config, Effect, FileSystem, Option, Path, Schema, SemVer, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { UxpManifest } from '#/manifest.shared';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADOBE: Partial<Record<NodeJS.Platform, Effect.Effect<string, Config.ConfigError>>> = {
    darwin: Effect.sync(() => join(homedir(), 'Library', 'Application Support', 'Adobe')),
    win32: Config.map(Config.String('APPDATA'), (roaming) => join(roaming, 'Adobe')),
};
const MACHINE: Partial<Record<NodeJS.Platform, string>> = { darwin: join('/', 'Library', 'Application Support', 'Adobe') };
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
    const fs = yield* FileSystem.FileSystem;
    const path = yield* Path.Path;
    const root = yield* adobeFolder;
    const registryFile = path.join(root, ...PluginsInfo.file(host.app));
    const externalFolder = path.join(root, 'UXP', 'Plugins', 'External');
    const folderName = `${id}_${SemVer.format(version)}`;
    const readExternal = fs.readDirectory(externalFolder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const [registryOption, folders] = yield* Effect.all([Effect.when(readRegistry(registryFile), Effect.succeed(UxpManifest.hosts[host.app].pluginsInfo)), readExternal], { concurrency: 'unbounded' });
    const registryState = Option.getOrUndefined(registryOption);
    const existingIndex = registryState === undefined ? -1 : registryState.plugins.findIndex(({ pluginId }) => pluginId === id);
    const target = path.join(externalFolder, folderName);
    const row = { ...registryState?.plugins[existingIndex], hostMinVersion: SemVer.format(host.minVersion), name, path: `$localPlugins/External/${folderName}`, pluginId: id, status: 'enabled', type: 'uxp', versionString: SemVer.format(version) };
    const earlier = [...folders.filter((each) => each.startsWith(`${id}_`)).map((each) => path.join(externalFolder, each)), ...Array.fromNullishOr(registryState?.plugins[existingIndex]?.path).map((entryPath) => entryPath.replace('$localPlugins', path.dirname(externalFolder))), path.join(root, 'CEP', 'extensions', id)];
    return {
        target,
        registry: registryState === undefined ? Option.none() : Option.some({ file: registryFile, text: applyEdits(registryState.text, modify(registryState.text, ['plugins', existingIndex === -1 ? registryState.plugins.length : existingIndex], row, {})) }),
        earlier: Array.dedupe(earlier).filter((entryPath) => path.relative(entryPath, target) !== ''),
    };
});
const listInstalled = Effect.fnUntraced(function* (app: UxpManifest['host']['app']) {
    if (!UxpManifest.hosts[app].pluginsInfo) {
        return Array.empty<(typeof PluginsInfo.Type)['plugins'][number]>();
    }
    const path = yield* Path.Path;
    const user = yield* adobeFolder;
    const files = [...Array.fromNullishOr(MACHINE[platform]), user].map((root) => path.join(root, ...PluginsInfo.file(app)));
    const registries = yield* Effect.forEach(files, readRegistry, { concurrency: 'unbounded' });
    return registries.flatMap(Struct.get('plugins'));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpPackage = { archive: '.ccx', platforms: Struct.keys(ADOBE), adobeFolder, planInstall, listInstalled } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPackage };
