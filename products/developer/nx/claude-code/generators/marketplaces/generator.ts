import { posix } from 'node:path';
import { escapeGlob, formatFiles, globAsync, normalizePath, type Tree, writeJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { runtime } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Equal, Option, Order, Predicate, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_MARKETPLACE = '.claude-plugin/marketplace.json';
const DEFAULT_PLUGINS_DIR = 'plugins';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        marketplace: Schema.optionalKey(Schema.NonEmptyString),
        pluginsDir: Schema.optionalKey(Schema.NonEmptyString),
    }),
) {}

const PluginManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));
class Row extends Schema.Opaque<Row>()(Schema.StructWithRest(Schema.Struct({ name: Schema.String, source: Schema.Unknown }), [Schema.Record(Schema.String, Schema.Unknown)])) {}
const Marketplace = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ name: Schema.String, plugins: Schema.Array(Row) }), [Schema.Record(Schema.String, Schema.Unknown)]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = <A>(tree: Tree, file: string, schema: Schema.Decoder<A, never>) =>
    Effect.fromOption(Option.fromNullishOr(tree.read(file, 'utf-8')), () => new Cause.NoSuchElementError(`${file} is absent`)).pipe(Effect.flatMap((text) => Schema.decodeEffect(schema)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = (tree: Tree, raw: Options = {}) =>
    runtime(
        Effect.gen(function* () {
            const options = yield* Schema.decodeEffect(Options)(raw);
            const marketplacePath = posix.normalize(normalizePath(options.marketplace ?? DEFAULT_MARKETPLACE)).replaceAll(/^\/+|\/+$/gu, '');
            const pluginsDir = posix.normalize(normalizePath(options.pluginsDir ?? DEFAULT_PLUGINS_DIR)).replaceAll(/^\/+|\/+$/gu, '') || '.';
            const held = yield* readJson(tree, marketplacePath, Marketplace);
            const released = Record.fromIterableBy(
                held.plugins.filter(({ source }) => !Predicate.isString(source)),
                Struct.get('name'),
            );
            const manifests = yield* Effect.tryPromise({
                try: () => globAsync(tree, [posix.join(escapeGlob(pluginsDir), '**', '{.claude-plugin,.codex-plugin}', 'plugin.json')]),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to locate plugin manifests under ${pluginsDir}`),
            });
            const uniqueByFolder = Array.dedupeWith(manifests.map(normalizePath).toSorted(Order.String), (left, right) => posix.dirname(posix.dirname(left)) === posix.dirname(posix.dirname(right)));
            const discovered = yield* Effect.forEach(
                uniqueByFolder,
                Effect.fnUntraced(function* (file) {
                    const folder = posix.dirname(posix.dirname(file));
                    const { name } = yield* readJson(tree, file, PluginManifest);
                    return { folder, row: Option.getOrElse(Record.get(released, name), (): Row => ({ name, source: folder === '.' ? '.' : `./${folder}` })) };
                }),
            );
            const duplicate = Array.findFirst(Record.toEntries(Array.groupBy(discovered, ({ row: { name } }) => name)), ([, entries]) => entries.length > 1);
            yield* Option.match(duplicate, {
                onNone: () => Effect.void,
                onSome: ([name, entries]) => Effect.fail(new Cause.IllegalArgumentError(`Duplicate plugin name "${name}" found in ${entries.map(Struct.get('folder')).join(', ')}`)),
            });
            const document = { ...held, plugins: discovered.map(Struct.get('row')).toSorted(Order.mapInput(Order.String, Struct.get('name'))) };
            const changed = !Equal.equals(held, document);
            yield* changed ? Effect.sync(() => writeJson(tree, marketplacePath, document)).pipe(Effect.andThen(Effect.tryPromise({ try: () => formatFiles(tree), catch: (cause) => new Cause.UnknownError(cause, 'Failed to format marketplace files') }))) : Effect.void;
            return {
                outOfSyncMessage: `The marketplace lists other plugins than the plugin folders under ${pluginsDir}/`,
                outOfSyncDetails: changed ? [marketplacePath] : [],
            } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
