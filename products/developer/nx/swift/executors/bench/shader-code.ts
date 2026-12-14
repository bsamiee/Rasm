import { globSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join, parse } from 'node:path';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Option, type Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTRY = /^"(?<name>[^"]+)"$[^]*?^!air\.(?<stage>kernel|visible) = /mu;
const UNBOUND = /^!air\.(?:function_constants|visible_function_references) = /mu;
const SECTION = /__(?:compute|visible)\s+(?<size>[\da-f]+)/u;

// --- [TABLES] --------------------------------------------------------------------------

const SCRIPTS: Record.ReadonlyRecord<string, (reference: string) => object> = {
    kernel: (reference) => ({ pipelines: { compute_pipelines: [{ compute_function: reference }] } }),
    visible: (reference) => ({ functions: { visible_functions: [{ function: reference }] } }),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const entriesOf = (disassembly: string) =>
    disassembly
        .split(/^source_filename = /mu)
        .filter((unit) => !UNBOUND.test(unit))
        .flatMap((unit) => Array.fromNullishOr(ENTRY.exec(unit)?.groups))
        .flatMap(({ name = '', stage = '' }) => Array.fromNullishOr(SCRIPTS[stage]).map((script) => ({ name, script: script(`alias:library#${name}`) })));

const translated = Effect.fnUntraced(function* ({ library, arch, name, script }: ReturnType<typeof entriesOf>[number] & { readonly library: string; readonly arch: string }) {
    const fs = yield* FileSystem.FileSystem;
    const folder = yield* fs.makeTempDirectoryScoped();
    const source = join(folder, 'entry.mtlp-json');
    const object = join(folder, 'entry.metallib');
    yield* fs.writeFileString(source, Formatter.formatJson({ libraries: { paths: [{ label: 'library', path: library }] }, ...script }));
    yield* run(['xcrun', 'metal-tt', '-arch', arch, source, '-o', object]);
    const { stdout } = yield* run(['xcrun', 'metal-objdump', '-h', object]);
    const size = yield* Option.fromNullishOr(SECTION.exec(stdout)?.groups?.['size']).pipe(Effect.fromOption, Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'native code section' }, name)));
    return { name, metrics: { pipeline_binary_bytes: { samples: [Number.parseInt(size, 16)], unit: 'bytes', budget: 'instructions', sampling: 'exact' } } } as const;
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const shaderCode = Effect.fnUntraced(function* (products: string) {
    const fs = yield* FileSystem.FileSystem;
    const arch = yield* Effect.map(run(['xcrun', 'metal-arch']), ({ stdout }) => stdout.trim());
    const measured = yield* Effect.forEach(
        globSync('*.bundle/**/*.metallib', { cwd: products }),
        Effect.fnUntraced(function* (file) {
            const library = join(yield* fs.makeTempDirectoryScoped(), 'library.metallib');
            yield* run(['xcrun', 'metal-strip', '-S', join(products, file), '-o', library]);
            const { stdout } = yield* run(['xcrun', 'metal-objdump', '--metallib', '-d', library]);
            const benchmarks = yield* Effect.forEach(entriesOf(stdout), (entry) => translated({ ...entry, library, arch }), { concurrency: availableParallelism() });
            return new Suite({ ecosystem: 'swift', suite: `${file.slice(0, file.indexOf('.bundle'))}-${parse(file).name}`, benchmarks });
        }, Effect.scoped),
    );
    return measured.filter(({ benchmarks }) => benchmarks.length > 0);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { shaderCode };
