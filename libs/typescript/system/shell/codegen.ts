import { Buffer } from 'node:buffer';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, ByteSize, Codegen, Effect, FileSystem, Path, Record, Schema, Stdio, Struct } from 'effect';
import { Carapace } from '#/programs/carapace';
import { Usage } from '#/programs/usage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeArguments = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]));
const decodeExports = Schema.decodeEffect(Carapace.Exports);
const encodeKey = Schema.encodeEffect(Schema.fromJsonString(Schema.String));
const encodeUsage = Schema.encodeEffect(Schema.fromJsonString(Usage));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, [folder, product]] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Stdio.Stdio.use(({ args }) => Effect.flatMap(args, decodeArguments))]);
        const { release, programs } = yield* Effect.flatMap(fs.readFileString(product), decodeExports);
        const rows = yield* Effect.forEach(
            Record.toEntries(programs),
            Effect.fnUntraced(function* ([name, usage]) {
                const entry = (yield* Effect.all([encodeKey(name), encodeUsage(usage)])).join(':');
                return { name, entry, bytes: ByteSize.bytes(Buffer.byteLength(entry) + 1) };
            }),
        );
        const limit = ByteSize.kibibytes(512);
        const overhead = ByteSize.bytes(2);
        const [, placed] = Array.mapAccum(rows, { chunk: 1, bytes: overhead }, (held, { name, entry, bytes }) => {
            const sum = ByteSize.sum(held.bytes, bytes);
            const next = ByteSize.isGreaterThan(sum, limit) ? { chunk: held.chunk + 1, bytes: ByteSize.sum(overhead, bytes) } : { chunk: held.chunk, bytes: sum };
            return [next, { file: `chunk${next.chunk}`, name, entry }];
        });
        const chunks = Record.toEntries(Array.groupBy(placed, Struct.get('file'))).map(([file, held]) => ({ file, text: `{${held.map(Struct.get('entry')).join(',')}}` }));
        const manifest = [
            ...chunks.map(({ file }) => `import ${file} from ${Codegen.literal(`#/programs/catalog/${file}.json`)} with { type: 'json' };`),
            '',
            `const chunks: { readonly [chunk in ${chunks.map(({ file }) => Codegen.literal(file)).join(' | ')}]: { readonly [program: string]: unknown } } = { ${chunks.map(Struct.get('file')).join(', ')} };`,
            'const programs: { readonly [program: string]: keyof typeof chunks } = {',
            ...placed.map(({ file, name }) => `    ${Codegen.propertyKey(name)}: ${Codegen.literal(file)},`),
            '};',
            `const manifest = { version: ${Codegen.literal(release.version)}, groups: [${Carapace.groups(release).map(Codegen.literal).join(', ')}], chunks, programs } as const;`,
            '',
            'export { manifest };',
            '',
        ].join('\n');
        const catalog = path.join(folder, 'programs', 'catalog');
        yield* fs.makeDirectory(catalog, { recursive: true });
        yield* Effect.forEach([...chunks.map(({ file, text }) => [`${file}.json`, text] as const), ['manifest.ts', manifest] as const], ([name, text]) => fs.writeFileString(path.join(catalog, name), text), { concurrency: 'unbounded', discard: true });
    }).pipe(Effect.provide(layer)),
);
