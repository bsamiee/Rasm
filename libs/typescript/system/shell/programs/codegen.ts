import { Buffer } from 'node:buffer';
import { availableParallelism } from 'node:os';
import * as NodeRuntime from '@effect/platform-node/NodeRuntime';
import * as NodeServices from '@effect/platform-node/NodeServices';
import { Array, Boolean, ByteSize, Effect, FileSystem, Function, Option, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { Carapace } from '#/programs/carapace';

// --- [MODELS] --------------------------------------------------------------------------

const Written = Schema.fromJsonString(Carapace);
const Sized = Schema.fromJsonString(Carapace.fields.programs);

// --- [OPERATIONS] ----------------------------------------------------------------------

const divider = (label: string) => `// --- [${label}] `.padEnd(90, '-');

// --- [COMPOSITION] ---------------------------------------------------------------------

Boolean.match(import.meta.main, {
    onFalse: Function.constVoid,
    onTrue: () =>
        NodeRuntime.runMain(
            Effect.gen(function* () {
                const [fs, path, { version, groups, completers }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.flatMap(Carapace.release, Effect.fromOption)]);
                const names = Record.keys(Record.filter(completers, (entries) => entries.some(({ group }) => group !== 'bridge')));
                const rows = yield* Effect.filterMapEffect(
                    names,
                    Effect.fnUntraced(function* (name) {
                        return yield* Option.match(yield* Carapace.describe(name), {
                            onNone: () => Effect.succeed(Result.failVoid),
                            onSome: Effect.fnUntraced(function* (usage) {
                                const text = yield* Effect.orDie(Schema.encodeEffect(Sized)({ [name]: usage }));
                                return Result.succeed({ name, usage, bytes: ByteSize.bytes(Buffer.byteLength(text)) });
                            }),
                        });
                    }),
                    { concurrency: availableParallelism() },
                ).pipe(Effect.map(Array.sort(Order.Struct({ name: Order.String }))));
                const limit = ByteSize.kibibytes(512);
                const [, placed] = Array.mapAccum(rows, { chunk: 1, bytes: ByteSize.zero }, (held, { name, usage, bytes }) => {
                    const sum = ByteSize.sum(held.bytes, bytes);
                    const next = ByteSize.isGreaterThan(sum, limit) ? { chunk: held.chunk + 1, bytes } : { chunk: held.chunk, bytes: sum };
                    return [next, { file: `chunk${next.chunk}`, name, usage }];
                });
                const chunks = yield* Effect.forEach(Record.toEntries(Array.groupBy(placed, Struct.get('file'))), ([file, held]) => Effect.orDie(Schema.encodeEffect(Written)({ version, groups, programs: Record.fromIterableWith(held, ({ name, usage }) => [name, usage]) })).pipe(Effect.map((text) => ({ file, text }))));
                const index = [...chunks.map(({ file }) => `import ${file} from '#/usage/${file}.json' with { type: 'json' };`), '', divider('CONSTANTS'), '', `const chunks = [${chunks.map(Struct.get('file')).join(', ')}] as const;`, '', divider('EXPORTS'), '', 'export { chunks };', ''].join('\n');
                yield* fs.remove('usage', { recursive: true, force: true });
                yield* fs.makeDirectory('usage', { recursive: true });
                yield* Effect.forEach([...chunks.map(({ file, text }) => [`${file}.json`, text] as const), ['chunks.ts', index] as const], ([file, text]) => fs.writeFileString(path.join('usage', file), text), { concurrency: 'unbounded', discard: true });
                yield* Effect.annotateLogs(Effect.logInfo('wrote carapace usage chunks'), {
                    version,
                    groups,
                    completers: rows.length,
                    chunks: Record.fromIterableWith(chunks, ({ file, text }) => [file, ByteSize.format(ByteSize.bytes(Buffer.byteLength(text)))]),
                });
            }).pipe(Effect.provide(NodeServices.layer)),
        ),
});
