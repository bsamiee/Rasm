import { readFile } from 'node:fs/promises';
import { compileFunction } from 'node:vm';
import { Array, Context, Effect, Function, Layer, Option, Predicate, Record } from 'effect';
import { PdfError } from '#/errors';
import { Paper } from '#/paper';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATE_FILE = /^page-(?<page>\d+)(?:\((?<plate>.+)\))?\.tif$/u;

const STANDARDS = {
    none: { args: [], compatibility: '1.6' },
    pdfx: { args: ['-dPDFX'], compatibility: '1.6' },
    'pdfa-1b': { args: ['-dPDFA=1', '-dPDFACompatibilityPolicy=1'], compatibility: '1.4' },
    'pdfa-2b': { args: ['-dPDFA=2', '-dPDFACompatibilityPolicy=1'], compatibility: '1.6' },
    'pdfa-3b': { args: ['-dPDFA=3', '-dPDFACompatibilityPolicy=1'], compatibility: '1.6' },
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class PdfSeparation extends Context.Service<PdfSeparation>()('@rasm/pdf/node/separation/PdfSeparation', {
    make: Effect.gen(function* () {
        const ghostscript = yield* Effect.cached(
            Effect.gen(function* () {
                const wasm = yield* Effect.try({ try: () => new URL(import.meta.resolve('@wasm-zoo/ghostscript/gs-core.wasm')), catch: ghostscriptError });
                const { source, compiled } = yield* Effect.all(
                    {
                        source: Effect.tryPromise({ try: () => readFile(new URL('gs-core.js', wasm), 'utf-8'), catch: ghostscriptError }),
                        compiled: Effect.tryPromise({ try: () => readFile(wasm), catch: ghostscriptError }).pipe(Effect.flatMap((binary) => Effect.tryPromise({ try: () => WebAssembly.compile(binary), catch: ghostscriptError }))),
                    },
                    { concurrency: 'unbounded' },
                );
                const scriptModule: { exports: unknown } = { exports: {} };
                return yield* Effect.try({
                    try: () => {
                        Reflect.apply(compileFunction(source, ['module', 'exports', 'WebAssembly'], { filename: new URL('gs-core.js', wasm).href }), undefined, [
                            scriptModule,
                            scriptModule.exports,
                            Object.create(WebAssembly, { instantiate: { value: (_binary: unknown, imports: WebAssembly.Imports) => WebAssembly.instantiate(compiled, imports).then((instance) => ({ instance, module: compiled })) } }),
                        ]);
                        return scriptModule.exports;
                    },
                    catch: ghostscriptError,
                }).pipe(
                    Effect.filterOrFail(
                        (
                            factory,
                        ): factory is (options: { readonly wasmBinary: Uint8Array; readonly print: (line: string) => void; readonly printErr: (line: string) => void }) => Promise<{
                            readonly FS: { mkdirTree(path: string): void; writeFile(path: string, data: Uint8Array): void; readFile(path: string): Uint8Array; readdir(path: string): string[] };
                            callMain(args: string[]): number;
                        }> => Predicate.isFunction(factory),
                        () => ghostscriptError(),
                    ),
                );
            }),
        );
        const run = Effect.fnUntraced(function* (args: readonly string[], inputs: Record.ReadonlyRecord<string, Uint8Array>) {
            const factory = yield* ghostscript;
            const stderr: string[] = [];
            const core = yield* Effect.tryPromise({
                try: () =>
                    factory({
                        wasmBinary: new Uint8Array(0),
                        print: Function.constVoid,
                        printErr: (line) => {
                            stderr.push(line);
                        },
                    }),
                catch: ghostscriptError,
            });
            const code = yield* Effect.try({
                try: () => {
                    core.FS.mkdirTree('/work');
                    core.FS.mkdirTree('/out');
                    Record.toEntries(inputs).forEach(([path, data]) => {
                        core.FS.writeFile(path, data);
                    });
                    return core.callMain([...args]);
                },
                catch: ghostscriptError,
            });
            yield* Effect.when(PdfError.of({ _tag: 'Exit', engine: 'ghostscript', code }, 'PdfSeparation.ghostscript')(stderr.join('\n')), Effect.succeed(code !== 0));
            return core.FS.readdir('/out')
                .filter((name) => name !== '.' && name !== '..')
                .map((name) => ({ name, bytes: core.FS.readFile(`/out/${name}`) }));
        });
        return {
            separatePlates: (bytes: Uint8Array, { dpi = 150, firstPage = 1, lastPage }: { readonly dpi?: number; readonly firstPage?: number; readonly lastPage?: number } = {}) =>
                Effect.fromResult(Paper.resolution(dpi)).pipe(
                    Effect.andThen(
                        run(
                            [
                                '-q',
                                '-dNOPAUSE',
                                '-dBATCH',
                                `-r${dpi}`,
                                `-dFirstPage=${firstPage}`,
                                ...Option.fromUndefinedOr(lastPage).pipe(
                                    Option.map((page) => `-dLastPage=${page}`),
                                    Option.toArray,
                                ),
                                '-sDEVICE=tiffsep',
                                '-sOutputFile=/out/page-%03d.tif',
                                '/work/input.pdf',
                            ],
                            { '/work/input.pdf': bytes },
                        ),
                    ),
                    Effect.map(
                        Array.flatMapNullishOr((output) =>
                            Option.fromNullishOr(PLATE_FILE.exec(output.name)?.groups).pipe(
                                Option.map(({ page, plate }) => ({ pageIndex: firstPage + Number(page) - 2, plate: Option.fromUndefinedOr(plate), tiff: output.bytes })),
                                Option.getOrUndefined,
                            ),
                        ),
                    ),
                    Effect.withSpan('PdfSeparation.separatePlates'),
                ),
            convert: Effect.fn('PdfSeparation.convert')(function* (
                bytes: Uint8Array,
                {
                    colorStrategy = 'CMYK',
                    standard = 'none',
                    compatibilityLevel = STANDARDS[standard].compatibility,
                    outputProfile,
                }: { readonly colorStrategy?: 'LeaveColorUnchanged' | 'CMYK' | 'RGB' | 'Gray'; readonly standard?: keyof typeof STANDARDS; readonly compatibilityLevel?: '1.4' | '1.5' | '1.6' | '1.7'; readonly outputProfile?: Uint8Array } = {},
            ) {
                const profile = Option.fromUndefinedOr(outputProfile);
                const outputs = yield* run(
                    [
                        '-q',
                        '-dNOPAUSE',
                        '-dBATCH',
                        '-sDEVICE=pdfwrite',
                        `-dCompatibilityLevel=${compatibilityLevel}`,
                        `-sColorConversionStrategy=${colorStrategy}`,
                        ...[colorStrategy].filter((strategy) => strategy !== 'LeaveColorUnchanged').map((strategy) => `-dProcessColorModel=/Device${strategy}`),
                        ...STANDARDS[standard].args,
                        ...profile.pipe(Option.as('-sOutputICCProfile=/work/output.icc'), Option.toArray),
                        '-sOutputFile=/out/converted.pdf',
                        '/work/input.pdf',
                    ],
                    Record.getSomes({ '/work/input.pdf': Option.some(bytes), '/work/output.icc': profile }),
                );
                return yield* Effect.fromOption(Array.findFirst(outputs, ({ name }) => name === 'converted.pdf')).pipe(Effect.mapBoth({ onSuccess: (output) => output.bytes, onFailure: PdfError.of({ _tag: 'Engine', engine: 'ghostscript' }, 'PdfSeparation.convert') }));
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(PdfSeparation, PdfSeparation.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ghostscriptError = PdfError.of({ _tag: 'Engine', engine: 'ghostscript' }, 'PdfSeparation.ghostscript');

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSeparation };
