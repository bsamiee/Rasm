import { posix } from 'node:path';
import { escapeGlob, formatFiles, globAsync, normalizePath, type Tree, writeJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { runtime } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Equal, Option, Order, Predicate, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        marketplace: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('.claude-plugin/marketplace.json'))),
        pluginsDir: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('plugins'))),
    }),
) {}

const PluginManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));
class Row extends Schema.Opaque<Row>()(Schema.StructWithRest(Schema.Struct({ name: Schema.String, source: Schema.Unknown }), [Schema.Record(Schema.String, Schema.Unknown)])) {}
const Marketplace = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ name: Schema.String, plugins: Schema.Array(Row) }), [Schema.Record(Schema.String, Schema.Unknown)]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = <A>(tree: Tree, file: string, schema: Schema.Decoder<A, never>) =>
    Effect.fromOption(Option.fromNullishOr(tree.read(file, 'utf-8')), () => new Cause.NoSuchElementError(`${file} is absent`)).pipe(Effect.flatMap((text) => Schema.decodeEffect(schema)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = (tree: Tree, raw: typeof Options.Encoded = {}) =>
    runtime(
        Effect.gen(function* () {
            const decoded = yield* Schema.decodeEffect(Options)(raw);
            const [marketplace, pluginsDir] = [paths.normalizeRoot(decoded.marketplace), paths.normalizeRoot(decoded.pluginsDir)];
            const held = yield* readJson(tree, marketplace, Marketplace);
            const released = Record.fromIterableBy(
                held.plugins.filter(({ source }) => !Predicate.isString(source)),
                Struct.get('name'),
            );
            const manifests = yield* Effect.tryPromise({
                try: () => globAsync(tree, [posix.join(escapeGlob(pluginsDir), '**', '{.claude-plugin,.codex-plugin}', 'plugin.json')]),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to locate plugin manifests under ${pluginsDir}`),
            });
            const discovered = yield* Effect.forEach(
                Array.dedupeWith(manifests.map(normalizePath).toSorted(Order.String), (left, right) => posix.dirname(posix.dirname(left)) === posix.dirname(posix.dirname(right))),
                Effect.fnUntraced(function* (file: string) {
                    const folder = posix.dirname(posix.dirname(file));
                    const { name } = yield* readJson(tree, file, PluginManifest);
                    return { folder, row: Option.getOrElse(Record.get(released, name), (): Row => ({ name, source: folder === '.' ? '.' : `./${folder}` })) };
                }),
            );
            const duplicated = Record.filter(
                Array.groupBy(discovered, ({ row }) => row.name),
                (entries) => entries.length > 1,
            );
            yield* Effect.when(new Cause.IllegalArgumentError(Record.collect(duplicated, (name, entries) => `Duplicate plugin name "${name}" found in ${entries.map(Struct.get('folder')).join(', ')}`).join('\n')), Effect.succeed(!Record.isEmptyRecord(duplicated)));
            const document = { ...held, plugins: discovered.map(Struct.get('row')).toSorted(Order.mapInput(Order.String, Struct.get('name'))) };
            const changed = !Equal.equals(held, document);
            yield* Effect.when(
                Effect.sync(() => writeJson(tree, marketplace, document)),
                Effect.succeed(changed),
            );
            yield* Effect.tryPromise({ try: () => formatFiles(tree), catch: (cause) => new Cause.UnknownError(cause, 'Failed to format marketplace files') });
            return {
                outOfSyncMessage: `The marketplace lists other plugins than the plugin folders under ${pluginsDir}/`,
                outOfSyncDetails: changed ? [marketplace] : [],
            } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
