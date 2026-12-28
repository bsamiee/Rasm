import { Buffer } from 'node:buffer';
import { Array, ByteSize, Codegen, Effect, FileSystem, Formatter, Record, Schema, Struct } from 'effect';
import { Carapace } from '#/programs/carapace';
import { Usage } from '#/programs/usage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeUsage = Schema.encodeEffect(Schema.fromJsonString(Usage));

const catalog = Effect.fnUntraced(function* ({ exports }: { readonly exports: string }) {
    const { release, programs } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(exports)).pipe(Effect.flatMap(Carapace.decodeExports));
    const rows = yield* Effect.forEach(
        Record.toEntries(programs).filter(([name]) => Record.has(release.completers, name)),
        Effect.fnUntraced(function* ([name, usage]) {
            const command = Carapace.supplement(usage, Record.get(programs, `${name}@unix`));
            const entry = `${Codegen.literal(name)}:${yield* encodeUsage(command)}`;
            return { name, entry, bytes: ByteSize.bytes(Buffer.byteLength(entry) + 1) };
        }),
    );
    const limit = ByteSize.kibibytes(512);
    const overhead = ByteSize.bytes(2);
    const [, catalogRows] = Array.mapAccum(rows, { chunk: 1, bytes: overhead }, (last, { entry, bytes }) => {
        const sum = ByteSize.sum(last.bytes, bytes);
        const next = ByteSize.isGreaterThan(sum, limit) ? { chunk: last.chunk + 1, bytes: ByteSize.sum(overhead, bytes) } : { chunk: last.chunk, bytes: sum };
        return [next, { file: `chunk${next.chunk}`, entry }];
    });
    const chunks = Record.map(Array.groupBy(catalogRows, Struct.get('file')), (entries) => `{${entries.map(Struct.get('entry')).join(',')}}`);
    const files = Record.keys(chunks);
    const definitions = [...files.map((file) => `import ${file} from ${Codegen.literal(`#/generated/${file}.json`)} with { type: 'json' };`), '', `const programs: Readonly<Record<string, unknown>> = { ${files.map((file) => `...${file}`).join(', ')} };`, '', 'export { programs };', ''].join('\n');
    const metadata = Formatter.formatJson({ version: release.version, groups: release.groups, programs: rows.map(Struct.get('name')) });
    return { ...Record.mapKeys(chunks, (file) => `${file}.json`), 'programs.ts': definitions, 'catalog.ts': `const catalog: { readonly version: string; readonly groups: readonly string[]; readonly programs: readonly string[] } = ${metadata};\n\nexport { catalog };\n` };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { generated: { sources: { exports: { package: 'carapace-exports', inputs: ['flake'] } }, make: catalog } };
