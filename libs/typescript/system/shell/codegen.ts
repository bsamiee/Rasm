import { Buffer } from 'node:buffer';
import { Array, ByteSize, Codegen, Effect, FileSystem, Record, Schema, Struct } from 'effect';
import { Carapace } from '#/programs/carapace';
import { Usage } from '#/programs/usage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeExports = Schema.decodeEffect(Carapace.Exports);
const encodeKey = Schema.encodeEffect(Schema.fromJsonString(Schema.String));
const encodeUsage = Schema.encodeEffect(Schema.fromJsonString(Usage));

const catalog = Effect.fnUntraced(function* ({ exports }: { readonly exports: string }) {
    const { release, programs } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(exports)).pipe(Effect.flatMap(decodeExports));
    const rows = yield* Effect.forEach(
        Record.toEntries(programs).filter(([name]) => Record.has(release.completers, name)),
        Effect.fnUntraced(function* ([name, usage]) {
            const command = Carapace.supplement(usage, Record.get(programs, `${name}@unix`));
            const entry = (yield* Effect.all([encodeKey(name), encodeUsage(command)])).join(':');
            return { name, entry, bytes: ByteSize.bytes(Buffer.byteLength(entry) + 1) };
        }),
    );
    const limit = ByteSize.kibibytes(512);
    const overhead = ByteSize.bytes(2);
    const [, catalogRows] = Array.mapAccum(rows, { chunk: 1, bytes: overhead }, (last, { name, entry, bytes }) => {
        const sum = ByteSize.sum(last.bytes, bytes);
        const next = ByteSize.isGreaterThan(sum, limit) ? { chunk: last.chunk + 1, bytes: ByteSize.sum(overhead, bytes) } : { chunk: last.chunk, bytes: sum };
        return [next, { file: `chunk${next.chunk}`, name, entry }];
    });
    const chunks = Record.map(Array.groupBy(catalogRows, Struct.get('file')), (entries) => `{${entries.map(Struct.get('entry')).join(',')}}`);
    const files = Record.keys(chunks);
    const manifest = [
        ...files.map((file) => `import ${file} from ${Codegen.literal(`#/generated/${file}.json`)} with { type: 'json' };`),
        '',
        `const chunks: { readonly [chunk in ${files.map(Codegen.literal).join(' | ')}]: { readonly [program: string]: unknown } } = { ${files.join(', ')} };`,
        'const programs: { readonly [program: string]: keyof typeof chunks } = {',
        ...catalogRows.map(({ file, name }) => `    ${Codegen.propertyKey(name)}: ${Codegen.literal(file)},`),
        '};',
        `const manifest = { version: ${Codegen.literal(release.version)}, groups: [${Carapace.groups(release).map(Codegen.literal).join(', ')}], chunks, programs } as const;`,
        '',
        'export { manifest };',
        '',
    ].join('\n');
    return { ...Record.mapKeys(chunks, (file) => `${file}.json`), 'manifest.ts': manifest };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { generated: { sources: { exports: { package: 'carapace-exports', inputs: ['flake'] } }, make: catalog } };
