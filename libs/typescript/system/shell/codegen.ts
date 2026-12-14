import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { availableParallelism } from 'node:os';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, ByteSize, Codegen, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { ShellError } from '#/errors';
import { Carapace } from '#/programs/carapace';
import { Usage } from '#/programs/usage';

// --- [MODELS] --------------------------------------------------------------------------

const RawExports = Schema.fromJsonString(Schema.Record(Schema.String, Schema.String));
const encodeKey = Schema.encodeEffect(Schema.fromJsonString(Schema.String));
const encodeUsage = Schema.encodeEffect(Schema.fromJsonString(Usage));
const decodeRawExports = Schema.decodeEffect(RawExports);
const encodeRawExports = Schema.encodeEffect(RawExports);

// --- [OPERATIONS] ----------------------------------------------------------------------

const divider = (label: string) => `// --- [${label}] `.padEnd(90, '-');

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [fs, path, { version, groups, completers }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.flatMap(Carapace.release, (installed) => Effect.fromOption(installed, () => ShellError.of({ _tag: 'Host' }, 'carapace')))]);
    const names = Array.sort(Record.keys(Record.filter(completers, (entries) => entries.some(({ group }) => group !== 'bridge'))), Order.String);
    const cacheDir = path.join('.cache', 'carapace');
    const cacheFile = path.join(cacheDir, `${hash('sha256', `${version}\0${names.join('\0')}`)}.json`);
    const buildExports = Effect.forEach(names, (name) => Effect.map(Carapace.export(name), (raw) => [name, raw] as const), { concurrency: availableParallelism() * 2 }).pipe(
        Effect.map(Record.fromEntries),
        Effect.tap((fresh) =>
            Effect.gen(function* () {
                yield* fs.makeDirectory(cacheDir, { recursive: true });
                const staged = yield* fs.makeTempFileScoped({ directory: cacheDir, prefix: '.carapace-' });
                yield* fs.writeFileString(staged, yield* Effect.orDie(encodeRawExports(fresh)));
                yield* fs.rename(staged, cacheFile);
            }).pipe(Effect.scoped),
        ),
    );
    const exported = yield* fs.readFileString(cacheFile).pipe(
        Effect.flatMap(decodeRawExports),
        Effect.catchReason('PlatformError', 'NotFound', () => buildExports),
        Effect.catchTag('SchemaError', () => buildExports),
    );
    const rows = yield* Effect.filterMapEffect(
        names,
        Effect.fnUntraced(function* (name) {
            return yield* Option.match(yield* Carapace.decode(exported[name] ?? ''), {
                onNone: () => Effect.succeed(Result.failVoid),
                onSome: Effect.fnUntraced(function* (usage) {
                    const [key, value] = yield* Effect.orDie(Effect.all([encodeKey(name), encodeUsage(usage)]));
                    const entry = `${key}:${value}`;
                    return Result.succeed({ name, entry, bytes: ByteSize.bytes(Buffer.byteLength(entry) + 1) });
                }),
            });
        }),
    );
    const limit = ByteSize.kibibytes(512);
    const overhead = ByteSize.bytes(2);
    const [, placed] = Array.mapAccum(rows, { chunk: 1, bytes: overhead }, (held, { name, entry, bytes }) => {
        const sum = ByteSize.sum(held.bytes, bytes);
        const next = ByteSize.isGreaterThan(sum, limit) ? { chunk: held.chunk + 1, bytes: ByteSize.sum(overhead, bytes) } : { chunk: held.chunk, bytes: sum };
        return [next, { file: `chunk${next.chunk}`, name, entry }];
    });
    const chunks = Record.toEntries(Array.groupBy(placed, Struct.get('file'))).map(([file, held]) => ({
        file,
        text: `{${held.map(Struct.get('entry')).join(',')}}`,
    }));
    const manifest = [
        ...chunks.map(({ file }) => `import ${file} from ${Codegen.literal(`#/programs/catalog/${file}.json`)} with { type: 'json' };`),
        '',
        divider('CONSTANTS'),
        '',
        `const chunks: { readonly [chunk in ${chunks.map(({ file }) => Codegen.literal(file)).join(' | ')}]: { readonly [program: string]: unknown } } = { ${chunks.map(Struct.get('file')).join(', ')} };`,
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
