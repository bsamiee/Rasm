import { homedir } from 'node:os';
import { platform } from 'node:process';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Array, Cause, Config, Effect, FileSystem, Option, Path, Schema, SemVer, Struct } from 'effect';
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
    planInstall: Effect.fnUntraced(function* ({ id, name, version, host }: typeof UxpManifest.Package.Type) {
        const [fs, path, root] = yield* Effect.all([FileSystem.FileSystem, Path.Path, adobeFolder]);
        const externalFolder = path.join(root, 'UXP', 'Plugins', 'External');
        const folderName = `${id}_${SemVer.format(version)}`;
        const target = path.join(externalFolder, folderName);
        const readExternal = fs.readDirectory(externalFolder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
        const [registries, folders] = yield* Effect.all(
            [
                Effect.forEach(
                    Array.dedupeWith(
                        host.filter(({ app }) => UxpManifest.hosts[app].pluginsInfo),
                        (left, right) => left.app === right.app,
                    ),
                    Effect.fnUntraced(function* ({ app, minVersion }) {
                        const file = path.join(root, ...PluginsInfo.file(app));
                        const { text, plugins } = yield* readRegistry(file);
                        const existing = Array.findFirstWithIndex(plugins, ({ pluginId }) => pluginId === id);
                        const [previous, index] = Option.getOrElse(existing, () => [undefined, plugins.length] as const);
                        const row = { ...previous, hostMinVersion: SemVer.format(minVersion), name, path: `${LOCAL_PLUGINS}/External/${folderName}`, pluginId: id, status: 'enabled', type: 'uxp', versionString: SemVer.format(version) };
                        return {
                            file,
                            text: applyEdits(text, modify(text, ['plugins', index], row, {})),
                            prior: existing.pipe(
                                Option.flatMapNullishOr(([entry]) => entry.path?.replace(LOCAL_PLUGINS, () => path.dirname(externalFolder))),
                                Option.map(path.normalize),
                            ),
                        };
                    }),
                    { concurrency: 'unbounded' },
                ),
                readExternal,
            ],
            { concurrency: 'unbounded' },
        );
        const earlier = [...folders.filter((each) => each.startsWith(`${id}_`)).map((each) => path.join(externalFolder, each)), ...registries.flatMap(({ prior }) => Option.toArray(prior)), path.join(root, 'CEP', 'extensions', id)];
        return { target, registries: registries.map(Struct.pick(['file', 'text'])), earlier: Array.dedupe(earlier).filter((entryPath) => path.relative(entryPath, target) !== '') };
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
