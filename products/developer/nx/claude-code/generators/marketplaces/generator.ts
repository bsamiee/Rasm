import { posix } from 'node:path';
import { escapeGlob, formatFiles, globAsync, normalizePath, type Tree, writeJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Equal, Order, Predicate, Record, Schema, Struct } from 'effect';
import { Manifest } from '#/manifest';
import { Marketplace } from '#/marketplace';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        marketplace: Marketplace.Location,
        pluginsDir: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed('plugins'))),
    }),
) {}

const decodeOptions = Schema.decodeEffect(Options);

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = (tree: Tree, raw: typeof Options.Encoded = {}) =>
    Runtime(
        Effect.gen(function* () {
            const { marketplace, pluginsDir } = yield* decodeOptions(raw);
            const read = (file: string) => Effect.fromNullishOr(tree.read(file, 'utf-8'));
            const held = yield* Effect.flatMap(read(marketplace), NxWorkspace.decode(Marketplace.Json, marketplace));
            const manifests = yield* Effect.tryPromise({
                try: () => globAsync(tree, [posix.join(escapeGlob(pluginsDir), '**', '{.claude-plugin,.codex-plugin}', 'plugin.json')]),
                catch: NxError.from({ _tag: 'Unavailable' }, pluginsDir),
            });
            const discovered = yield* Effect.forEach(
                Array.dedupeWith(manifests.map(normalizePath).toSorted(Order.String), (left, right) => Manifest.root(left) === Manifest.root(right)),
                (file) =>
                    read(file).pipe(
                        Effect.flatMap(NxWorkspace.decode(Manifest.Json, file)),
                        Effect.map(({ name }) => {
                            const folder = Manifest.root(file);
                            return {
                                folder,
                                row: held.plugins.find((plugin) => plugin.name === name && !Predicate.isString(plugin.source)) ?? { name, source: Marketplace.source(folder) },
                            };
                        }),
                    ),
            );
            yield* Effect.validate(Record.values(Array.groupBy(discovered, ({ row }) => row.name)), (entries) => (Predicate.isTupleOf(entries, 1) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Ambiguous', candidates: Array.map(entries, Struct.get('folder')) }, entries[0].row.name))));
            const document = { ...held, plugins: discovered.map(Struct.get('row')).toSorted(Order.mapInput(Order.String, Struct.get('name'))) };
            const changed = !Equal.equals(held, document);
            yield* changed ? Effect.sync(() => writeJson(tree, marketplace, document)) : Effect.void;
            yield* Array.isReadonlyArrayNonEmpty(tree.listChanges())
                ? Effect.tryPromise({ try: () => formatFiles(tree), catch: NxError.from({ _tag: 'Refused', detail: 'Could not format marketplace edits' }, marketplace) })
                : Effect.void;
            return {
                outOfSyncMessage: `The marketplace lists other plugins than the plugin folders under ${pluginsDir}/`,
                outOfSyncDetails: changed ? [marketplace] : [],
            } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
