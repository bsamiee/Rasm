import { homedir } from 'node:os';
import { join } from 'node:path';
import { platform } from 'node:process';
import { HostError } from '@rasm/object-model/host-error';
import { Array, Cause, Config, Effect, FileSystem, Option, Path, Schema, SemVer, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { UxpManifest } from '#/manifest.shared';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADOBE: Partial<Record<NodeJS.Platform, Config.Config<string>>> = {
    darwin: Config.succeed(join(homedir(), 'Library', 'Application Support', 'Adobe')),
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
const placement = Effect.fnUntraced(function* ({ id, name, version, host }: typeof UxpManifest.Package.Type) {
    const fs = yield* FileSystem.FileSystem;
    const path = yield* Path.Path;
    const root = yield* adobeFolder;
    const [registry, external, folder] = [path.join(root, ...PluginsInfo.file(host.app)), path.join(root, 'UXP', 'Plugins', 'External'), `${id}_${SemVer.format(version)}`];
    const before = yield* fs.readFileString(registry).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(UNLISTED)));
    const folders = yield* fs.readDirectory(external).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const { plugins: rows } = yield* Effect.mapError(Schema.decodeEffect(PluginsInfo)(before), HostError.refused(`plugins array of ${registry}`));
    const held = rows.findIndex(({ pluginId }) => pluginId === id);
    const target = path.join(external, folder);
    const row = { ...rows[held], hostMinVersion: SemVer.format(host.minVersion), name, path: `$localPlugins/External/${folder}`, pluginId: id, status: 'enabled', type: 'uxp', versionString: SemVer.format(version) };
    const earlier = [...folders.filter((each) => each.startsWith(`${id}_`)).map((each) => path.join(external, each)), ...Array.fromNullishOr(rows[held]?.path).map((at) => at.replace('$localPlugins', path.dirname(external))), path.join(root, 'CEP', 'extensions', id)];
    return {
        target,
        registry: UxpManifest.hosts[host.app].pluginsInfo ? Option.some({ file: registry, text: applyEdits(before, modify(before, ['plugins', held === -1 ? rows.length : held], row, {})) }) : Option.none(),
        earlier: Array.dedupe(earlier).filter((at) => path.relative(at, target) !== ''),
    };
});

const installed = Effect.fnUntraced(function* (app: UxpManifest['host']['app']) {
    const fs = yield* FileSystem.FileSystem;
    const path = yield* Path.Path;
    const user = yield* adobeFolder;
    const registries = [...Array.fromNullishOr(MACHINE[platform]), user].map((root) => path.join(root, ...PluginsInfo.file(app)));
    const listed = yield* Effect.forEach(
        registries,
        (registry) =>
            fs.readFileString(registry).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(UNLISTED)),
                Effect.flatMap((text) => Effect.mapError(Schema.decodeEffect(PluginsInfo)(text), HostError.refused(`plugins array of ${registry}`))),
            ),
        { concurrency: 'unbounded' },
    );
    return listed.flatMap(Struct.get('plugins'));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpPackage = { archive: '.ccx', platforms: Struct.keys(ADOBE), adobeFolder, placement, installed } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPackage };
