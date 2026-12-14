import { availableParallelism } from 'node:os';
import { join, parse } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { Suite } from '@rasm/benchmark/suite';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Formatter, Option, type Record, Schema, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTRY = /^"(?<name>[^"]+)"$[^]*?^!air\.(?<stage>kernel|visible) = /mu;
const UNBOUND = /^!air\.(?:function_constants|visible_function_references) = /mu;
const SECTION = /__(?:compute|visible)\s+(?<size>[\da-f]+)/u;
const BUNDLED_METALLIB = /^[^/]+\.bundle\/.*\.metallib$/u;
const SCRIPTS: Record.ReadonlyRecord<string, (reference: string) => object> = {
    kernel: (reference) => ({ pipelines: { compute_pipelines: [{ compute_function: reference }] } }),
    visible: (reference) => ({ functions: { visible_functions: [{ function: reference }] } }),
};

// --- [MODELS] --------------------------------------------------------------------------

const decodeDisplays = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ SPDisplaysDataType: Schema.NonEmptyArray(Schema.Struct({ sppci_model: Schema.NonEmptyString, sppci_cores: Schema.NonEmptyString })) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const entriesOf = (disassembly: string) =>
    disassembly
        .split(/^source_filename = /mu)
        .filter((unit) => !UNBOUND.test(unit))
        .flatMap((unit) => Array.fromNullishOr(ENTRY.exec(unit)?.groups))
        .flatMap(({ name = '', stage = '' }) => Array.fromNullishOr(SCRIPTS[stage]).map((script) => ({ name, script: script(`alias:library#${name}`) })));

const translateEntry = Effect.fnUntraced(function* ({ library, arch, name, script }: ReturnType<typeof entriesOf>[number] & { readonly library: string; readonly arch: string }) {
    const fs = yield* FileSystem.FileSystem;
    const folder = yield* fs.makeTempDirectoryScoped();
    const source = join(folder, 'entry.mtlp-json');
    const object = join(folder, 'entry.metallib');
    yield* fs.writeFileString(source, Formatter.formatJson({ libraries: { paths: [{ label: 'library', path: library }] }, ...script }));
    yield* run(['xcrun', 'metal-tt', '-arch', arch, source, '-o', object]);
    const { stdout } = yield* run(['xcrun', 'metal-objdump', '-h', object]);
    const size = yield* Option.fromNullishOr(SECTION.exec(stdout)?.groups?.['size']).pipe(Effect.fromOption, Effect.mapError(BenchmarkError.from({ _tag: 'Missing', expected: 'native code section' }, name)));
    return { name, metrics: { pipeline_binary_bytes: { samples: [Number.parseInt(size, 16)], unit: 'bytes', budget: 'instructions', sampling: 'exact' } } } as const;
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShaderCode = {
    gpuIdentity: run(['system_profiler', 'SPDisplaysDataType', '-json']).pipe(
        Effect.flatMap(({ stdout }) => decodeDisplays(stdout)),
        Effect.mapBoth({ onSuccess: ({ SPDisplaysDataType: [{ sppci_model, sppci_cores }] }) => `${String.toLowerCase(sppci_model).replaceAll(/[^a-z0-9]+/gu, '-')}-${sppci_cores}-core`, onFailure: BenchmarkError.from({ _tag: 'Missing', expected: 'GPU model and core count' }, 'metal') }),
    ),
    instrumentation: Effect.forEach(['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const, (name) => Config.String(name).pipe(Config.option, Effect.map(Option.filter((v) => v !== '' && v !== '0')), Effect.map(Option.map((v) => `${name}=${v}`)))).pipe(
        Effect.map(Array.getSomes),
    ),
    measure: Effect.fnUntraced(function* (products: string, ecosystem: string = 'metal') {
        const fs = yield* FileSystem.FileSystem;
        const arch = yield* Effect.map(run(['xcrun', 'metal-arch']), ({ stdout }) => stdout.trim());
        const files = (yield* fs.readDirectory(products, { recursive: true }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())))).filter((entry) => BUNDLED_METALLIB.test(entry)).toSorted();
        const measured = yield* Effect.forEach(
            files,
            Effect.fnUntraced(function* (file) {
                const library = join(yield* fs.makeTempDirectoryScoped(), 'library.metallib');
                yield* run(['xcrun', 'metal-strip', '-S', join(products, file), '-o', library]);
                const { stdout } = yield* run(['xcrun', 'metal-objdump', '--metallib', '-d', library]);
                const benchmarks = yield* Effect.forEach(entriesOf(stdout), (entry) => translateEntry({ ...entry, library, arch }), { concurrency: availableParallelism() });
                return new Suite({ ecosystem, suite: `${file.slice(0, file.indexOf('.bundle'))}-${parse(file).name}`, benchmarks });
            }, Effect.scoped),
        );
        return measured.filter(({ benchmarks }) => benchmarks.length > 0);
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShaderCode };
