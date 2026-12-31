import { Buffer } from 'node:buffer';
import { join } from 'node:path';
import { Array, ByteSize, Codegen, Effect, FileSystem, Formatter, Record, Schema, Struct } from 'effect';
import { Carapace } from '#/programs/carapace';
import { Usage } from '#/programs/usage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRelease = Schema.decodeEffect(Schema.fromJsonString(Carapace));
const encodeUsage = Schema.encodeEffect(Schema.fromJsonString(Usage));

const catalog = Effect.fnUntraced(function* ({ exports }: { readonly exports: string }) {
    const fs = yield* FileSystem.FileSystem;
    const release = yield* fs.readFileString(join(exports, 'release.json')).pipe(Effect.flatMap(decodeRelease));
    const directory = join(exports, 'programs');
    const programs = new Set((yield* fs.readDirectory(directory)).toSorted());
    const rows = yield* Effect.forEach(
        programs.values().filter((name) => Record.has(release.completers, name)),
        Effect.fnUntraced(function* (name) {
            const usage = yield* Carapace.read(join(directory, name));
            const unix = `${name}@unix`;
            const command = Carapace.supplement(usage, yield* programs.has(unix) ? Effect.asSome(Carapace.read(join(directory, unix))) : Effect.succeedNone);
            const entry = `${Codegen.literal(name)}:${yield* encodeUsage(command)}`;
            return { name, entry, aliases: command.aliases };
        }),
    );
    const limit = ByteSize.toNumberUnsafe(ByteSize.kibibytes(512));
    const [, catalogRows] = Array.mapAccum(rows, { chunk: 1, bytes: 1 }, (last, row) => {
        const bytes = Buffer.byteLength(row.entry) + 1;
        const next = last.bytes + bytes > limit ? { chunk: last.chunk + 1, bytes: bytes + 1 } : { chunk: last.chunk, bytes: last.bytes + bytes };
        return [next, { file: `chunk${next.chunk}`, ...row }];
    });
    const chunks = Record.map(Array.groupBy(catalogRows, Struct.get('file')), (entries) => `{${entries.map(Struct.get('entry')).join(',')}}`);
    const files = Record.keys(chunks);
    const references = catalogRows.flatMap(({ name, file, aliases }) => aliases.map((alias) => `${Codegen.literal(alias)}: ${file}[${Codegen.literal(name)}]`));
    const definitions = [
        "import type { Usage } from '#/programs/usage';",
        ...files.map((file) => `import ${file} from ${Codegen.literal(`#/generated/${file}.json`)} with { type: 'json' };`),
        '',
        `const programs: Readonly<Record<string, typeof Usage.Encoded>> = { ${[...references, ...files.map((file) => `...${file}`)].join(', ')} };`,
        '',
        'export { programs };',
        '',
    ].join('\n');
    const metadata = Formatter.formatJson({ version: release.version, groups: release.groups, programs: Array.dedupe(rows.flatMap(({ name, aliases }) => [name, ...aliases])).toSorted() });
    return { ...Record.mapKeys(chunks, (file) => `${file}.json`), 'programs.ts': definitions, 'catalog.ts': `const catalog: { readonly version: string; readonly groups: readonly string[]; readonly programs: readonly string[] } = ${metadata};\n\nexport { catalog };\n` };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { generated: { sources: { exports: { package: 'carapace-exports', inputs: ['flake'] } }, make: catalog } };
