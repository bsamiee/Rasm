import { executor } from '@rasm/nx/executor';
import { install } from '@rasm/nx/install';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Console, Effect, FileSystem, Option, Path, Schema, SemVer, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { adobeFolder } from '#/adobe';
import { UxpError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCAL_PLUGINS = '$localPlugins';

// --- [MODELS] --------------------------------------------------------------------------

const PluginsInfo = Schema.fromJsonString(Schema.Struct({ plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ pluginId: Schema.NonEmptyString, path: Schema.optionalKey(Schema.String) }), [Schema.Record(Schema.String, Schema.Unknown)])) }));

const Registered = Schema.Struct({
    hostMinVersion: Schema.String,
    name: Schema.NonEmptyString,
    path: Schema.String,
    pluginId: Schema.NonEmptyString,
    status: Schema.tag('enabled'),
    type: Schema.tag('uxp'),
    versionString: Schema.String,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const installUxp = executor(
    Schema.Struct({}).annotate({
        description: 'Installs an unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry, replacing earlier folders and CEP extensions',
    }),
    function* (_options, context) {
        const [fs, path, adobe] = yield* Effect.all([FileSystem.FileSystem, Path.Path, adobeFolder]);
        const external = path.join(adobe, 'UXP', 'Plugins', 'External');
        yield* Effect.forEach(
            yield* Manifest.locate(context),
            Effect.fnUntraced(function* ({ manifest, folder, entries }) {
                const installed = `${manifest.id}_${SemVer.format(manifest.version)}`;
                const target = path.join(external, installed);
                const listed = yield* Effect.catchReason(fs.readDirectory(external), 'PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()));
                const [staged, registries] = yield* Effect.all([
                    fs.makeTempDirectoryScoped(),
                    Effect.forEach(
                        Array.dedupeWith(
                            manifest.hosts.filter(({ app }) => app !== 'AI'),
                            (left, right) => left.app === right.app,
                        ),
                        Effect.fnUntraced(function* ({ app, minVersion }) {
                            const file = path.join(adobe, 'UXP', 'PluginsInfo', 'v1', `${app}.json`);
                            const text = yield* Effect.catchReason(fs.readFileString(file), 'PlatformError', 'NotFound', () => Effect.succeed('{"plugins":[]}'));
                            const { plugins } = yield* Schema.decodeEffect(PluginsInfo)(text).pipe(Effect.mapError(UxpError.of({ _tag: 'Undecodable' }, file)));
                            const existing = Array.findFirstWithIndex(plugins, ({ pluginId }) => pluginId === manifest.id);
                            const [previous, index] = Option.getOrElse(existing, () => [undefined, plugins.length] as const);
                            const row = Registered.make({ pluginId: manifest.id, name: manifest.name, path: `${LOCAL_PLUGINS}/External/${installed}`, versionString: SemVer.format(manifest.version), hostMinVersion: SemVer.format(minVersion) });
                            const staging = yield* fs.makeTempFileScoped();
                            yield* fs.writeFileString(staging, applyEdits(text, modify(text, ['plugins', index], { ...previous, ...row }, { formattingOptions: versionActions.detectJsonFormatting(text) })));
                            return { staged: [staging, file] as const, prior: Option.flatMapNullishOr(existing, ([entry]) => entry.path?.split(LOCAL_PLUGINS).join(path.dirname(external))) };
                        }),
                        { concurrency: 'unbounded' },
                    ),
                ]);
                yield* Effect.forEach(entries, ([relative, source]) => Effect.andThen(fs.makeDirectory(path.dirname(path.join(staged, relative)), { recursive: true }), fs.copyFile(source, path.join(staged, relative))), { concurrency: 'unbounded', discard: true });
                yield* install([[staged, target], ...registries.map(Struct.get('staged'))]);
                yield* Effect.forEach(
                    Array.dedupe([...listed.filter((entry) => entry.startsWith(`${manifest.id}_`)).map((entry) => path.join(external, entry)), ...registries.flatMap(({ prior }) => prior.pipe(Option.map(path.normalize), Option.toArray)), path.join(adobe, 'CEP', 'extensions', manifest.id)]).filter(
                        (earlier) => path.relative(earlier, target) !== '',
                    ),
                    (earlier) => fs.remove(earlier, { recursive: true, force: true }),
                    { concurrency: 'unbounded', discard: true },
                );
                yield* Console.log(`installed: ${folder} -> ${target}`);
            }, Effect.scoped),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installUxp };
