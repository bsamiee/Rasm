import { Buffer } from 'node:buffer';
import { availableParallelism } from 'node:os';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, ByteSize, Codegen, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { ShellError } from '#/errors';
import { Carapace } from '#/programs/carapace';

// --- [MODELS] --------------------------------------------------------------------------

const Programs = Schema.fromJsonString(Carapace.fields.programs);

// --- [OPERATIONS] ----------------------------------------------------------------------

const divider = (label: string) => `// --- [${label}] `.padEnd(90, '-');

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [fs, path, { version, groups, completers }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.flatMap(Carapace.release, (installed) => Effect.fromOption(installed, () => ShellError.of({ _tag: 'Host' }, 'carapace')))]);
    const names = Record.keys(Record.filter(completers, (entries) => entries.some(({ group }) => group !== 'bridge')));
    const rows = yield* Effect.filterMapEffect(
        names,
        Effect.fnUntraced(function* (name) {
            return yield* Option.match(yield* Carapace.describe(name), {
                onNone: () => Effect.succeed(Result.failVoid),
                onSome: Effect.fnUntraced(function* (usage) {
                    const text = yield* Effect.orDie(Schema.encodeEffect(Programs)({ [name]: usage }));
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
    const chunks = yield* Effect.forEach(Record.toEntries(Array.groupBy(placed, Struct.get('file'))), ([file, held]) =>
        Effect.orDie(Schema.encodeEffect(Programs)(Record.fromIterableWith(held, ({ name, usage }) => [name, usage]))).pipe(Effect.map((text) => ({ file, text }))),
    );
    const manifest = [
        divider('CONSTANTS'),
        '',
        `const chunks: { readonly [chunk in ${chunks.map(({ file }) => Codegen.literal(file)).join(' | ')}]: () => Promise<{ readonly default: { readonly [program: string]: unknown } }> } = {`,
        ...chunks.map(({ file }) => `    ${Codegen.propertyKey(file)}: () => import(${Codegen.literal(`#/programs/catalog/${file}.json`)}, { with: { type: 'json' } }),`),
        '};',
        'const programs: { readonly [program: string]: keyof typeof chunks } = {',
        ...placed.map(({ file, name }) => `    ${Codegen.propertyKey(name)}: ${Codegen.literal(file)},`),
        '};',
        `const manifest = { version: ${Codegen.literal(version)}, groups: [${groups.map(Codegen.literal).join(', ')}], chunks, programs } as const;`,
        '',
        divider('EXPORTS'),
        '',
        'export { manifest };',
        '',
    ].join('\n');
    const catalog = path.join('programs', 'catalog');
    yield* fs.remove(catalog, { recursive: true, force: true });
    yield* fs.makeDirectory(catalog, { recursive: true });
    yield* Effect.forEach([...chunks.map(({ file, text }) => [`${file}.json`, text] as const), ['manifest.ts', manifest] as const], ([file, text]) => fs.writeFileString(path.join(catalog, file), text), { concurrency: 'unbounded', discard: true });
    yield* Effect.annotateLogs(Effect.logInfo('wrote carapace usage chunks'), {
        version,
        groups,
        completers: rows.length,
        chunks: Record.fromIterableWith(chunks, ({ file, text }) => [file, ByteSize.format(ByteSize.bytes(Buffer.byteLength(text)))]),
    });
});

if (import.meta.main) {
    runMain(main.pipe(Effect.provide(layer)));
}
