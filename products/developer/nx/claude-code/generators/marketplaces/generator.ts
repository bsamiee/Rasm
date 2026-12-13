import { posix } from 'node:path';
import { escapeGlob, formatFiles, globAsync, normalizePath, type Tree, writeJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Equal, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { Manifest } from '#/manifest';
import { Marketplace } from '#/marketplace';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        marketplace: Marketplace.Location,
        pluginsDir: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('plugins'))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readSchema = <S extends Schema.Top>(tree: Tree, file: string, schema: S) =>
    Effect.fromNullishOr(tree.read(file, 'utf-8')).pipe(
        Effect.mapError(() => new Cause.UnknownError(file, `Failed to read ${file}`)),
        Effect.flatMap(Schema.decodeUnknownEffect(schema)),
        Effect.mapError((cause) => (Cause.isUnknownError(cause) ? cause : new Cause.UnknownError(cause, `Failed to decode ${file}`))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = (tree: Tree, raw: typeof Options.Encoded = {}) =>
    Runtime(
        Effect.gen(function* () {
            const decoded = yield* Schema.decodeEffect(Options)(raw).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, 'Invalid generator options')));
            const marketplace = NxWorkspace.normalizeRoot(decoded.marketplace);
            const pluginsDir = NxWorkspace.normalizeRoot(decoded.pluginsDir);
            const held = yield* readSchema(tree, marketplace, Marketplace.Json);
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
                    const { name } = yield* readSchema(tree, file, Manifest.Named);
                    return { folder, row: Option.getOrElse(Record.get(released, name), (): Marketplace['plugins'][number] => ({ name, source: Marketplace.relative(folder) })) };
                }),
            );
            const duplicated = Record.filter(
                Array.groupBy(discovered, ({ row }) => row.name),
                (entries) => entries.length > 1,
            );
            yield* Record.isEmptyRecord(duplicated) ? Effect.void : new Cause.IllegalArgumentError(Record.collect(duplicated, (name, entries) => `Duplicate plugin name "${name}" found in ${entries.map(Struct.get('folder')).join(', ')}`).join('\n'));
            const document = { ...held, plugins: discovered.map(Struct.get('row')).toSorted(Order.mapInput(Order.String, Struct.get('name'))) };
            const changed = !Equal.equals(held, document);
            yield* changed ? Effect.sync(() => writeJson(tree, marketplace, document)) : Effect.void;
            yield* Effect.tryPromise({ try: () => formatFiles(tree), catch: (cause) => new Cause.UnknownError(cause, 'Failed to format marketplace files') });
            return {
                outOfSyncMessage: `The marketplace lists other plugins than the plugin folders under ${pluginsDir}/`,
                outOfSyncDetails: changed ? [marketplace] : [],
            } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
