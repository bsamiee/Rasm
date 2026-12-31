import { posix } from 'node:path';
import { escapeGlob, formatFiles, globAsync, type Tree, writeJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Equal, Order, Predicate, Record, Schema, Struct } from 'effect';
import { ClaudeCodeManifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ marketplace: ClaudeCodeManifest.MarketplaceFile, pluginsDir: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed('plugins'))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Options);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const writeMarketplace = (tree: Tree, raw: typeof Options.Encoded = {}) =>
    NxRuntime(
        Effect.gen(function* () {
            const { marketplace, pluginsDir } = yield* decodeOptions(raw);
            const read = (file: string) => Effect.fromNullishOr(tree.read(file, 'utf-8'));
            const current = yield* Effect.flatMap(read(marketplace), NxWorkspace.decode(ClaudeCodeManifest.Marketplace, marketplace));
            const manifests = yield* Effect.tryPromise({ try: () => globAsync(tree, [posix.join(escapeGlob(pluginsDir), '**', '{.claude-plugin,.codex-plugin}', 'plugin.json')]), catch: NxError.from({ _tag: 'Unavailable' }, pluginsDir) });
            const archived = new Map(current.plugins.filter(({ source }) => !Predicate.isString(source)).map((plugin) => [plugin.name, plugin] as const));
            const discovered = yield* Effect.forEach(Record.toEntries(Array.groupBy(manifests.toSorted(Order.String), ClaudeCodeManifest.root)), ([folder, [file]]) =>
                read(file).pipe(
                    Effect.flatMap(NxWorkspace.decode(ClaudeCodeManifest.Json, file)),
                    Effect.map(({ name }) => ({ folder, row: archived.get(name) ?? { name, source: folder === '.' ? folder : `./${folder}` } })),
                ),
            );
            yield* Effect.validate(Record.values(Array.groupBy(discovered, ({ row }) => row.name)), (entries) => (Predicate.isTupleOf(entries, 1) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Ambiguous', candidates: Array.map(entries, Struct.get('folder')) }, entries[0].row.name))));
            const document = { ...current, plugins: discovered.map(Struct.get('row')).toSorted(Order.mapInput(Order.String, Struct.get('name'))) };
            const changed = !Equal.equals(current, document);
            yield* changed
                ? Effect.tryPromise({
                      try: () => {
                          writeJson(tree, marketplace, document);
                          return formatFiles(tree);
                      },
                      catch: NxError.from({ _tag: 'Refused', detail: 'Could not format marketplace edits' }, marketplace),
                  })
                : Effect.void;
            return { outOfSyncMessage: `The marketplace lists other plugins than the plugin folders under ${pluginsDir}/`, outOfSyncDetails: changed ? [marketplace] : [] } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { writeMarketplace };
