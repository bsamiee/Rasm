import { readFile } from 'node:fs/promises';
import { compileFunction } from 'node:vm';
import { Array, Context, Effect, Function, Layer, Option, Predicate, Record, String, Struct } from 'effect';
import { ColorSpace } from 'mupdf';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';
import { Paper } from '#/paper';

// --- [TYPES] ---------------------------------------------------------------------------

type Ghostscript = (options: { readonly wasmBinary: Uint8Array; readonly print: (line: string) => void; readonly printErr: (line: string) => void }) => Promise<{
    readonly FS: { mkdirTree(path: string): void; writeFile(path: string, data: Uint8Array): void; readFile(path: string): Uint8Array; readdir(path: string): string[] };
    callMain(args: string[]): number;
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHANNELS = { cyan: 0, magenta: 1, yellow: 2, black: 3 };
const PROCESS_PLATES = new Set<string>(Struct.keys(CHANNELS).map(String.capitalize));
const PLATE_FILE = /^page-(?<page>\d+)(?:\((?<plate>.+)\))?\.tif$/u;

const STANDARDS = {
    none: { args: [], compatibility: '1.6' },
    pdfx: { args: ['-dPDFX'], compatibility: '1.6' },
    'pdfa-1b': { args: ['-dPDFA=1', '-dPDFACompatibilityPolicy=1'], compatibility: '1.4' },
    'pdfa-2b': { args: ['-dPDFA=2', '-dPDFACompatibilityPolicy=1'], compatibility: '1.6' },
    'pdfa-3b': { args: ['-dPDFA=3', '-dPDFACompatibilityPolicy=1'], compatibility: '1.6' },
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class PdfSeparation extends Context.Service<PdfSeparation>()('@rasm/pdf/separation/PdfSeparation', {
    make: Effect.gen(function* () {
        const documents = yield* PdfDocument;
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
                            Object.create(WebAssembly, { instantiate: { value: (...[, imports]: [unknown, WebAssembly.Imports]) => WebAssembly.instantiate(compiled, imports).then((instance) => ({ instance, module: compiled })) } }),
                        ]);
                        return scriptModule.exports;
                    },
                    catch: ghostscriptError,
                }).pipe(
                    Effect.filterOrFail(
                        (factory): factory is Ghostscript => Predicate.isFunction(factory),
                        () => ghostscriptError(),
                    ),
                );
            }),
        );
        return {
            inkCoverage: Effect.fn('PdfSeparation.inkCoverage')(function* (bytes: Uint8Array, { dpi = 150, limit = 300, pages, ...options }: { readonly dpi?: number; readonly limit?: number; readonly pages?: readonly number[]; readonly password?: string } = {}) {
                const document = yield* documents.open(bytes, options);
                const indices = pages ?? Array.allocate(document.pageCount).keys().toArray();
                const pixmaps = yield* Effect.forEach(indices, (pageIndex) => document.render(pageIndex, { dpi, colorspace: ColorSpace.DeviceCMYK }));
                return Array.zipWith(indices, pixmaps, (pageIndex, pixmap) => ({ pageIndex, ...readCoverage(pixmap.getPixels(), limit) }));
            }, Effect.scoped),
            separatePlates: Effect.fn('PdfSeparation.separatePlates')(function* (bytes: Uint8Array, { dpi = 150, firstPage = 1, lastPage }: { readonly dpi?: number; readonly firstPage?: number; readonly lastPage?: number } = {}) {
                yield* Effect.fromResult(Paper.resolution(dpi));
                const outputs = yield* runGhostscript(
                    yield* ghostscript,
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
                );
                return readPlates(outputs, firstPage);
            }),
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
                const outputs = yield* runGhostscript(
                    yield* ghostscript,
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
    static readonly layer = Layer.effect(PdfSeparation, PdfSeparation.make).pipe(Layer.provide(PdfDocument.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ghostscriptError = PdfError.of({ _tag: 'Engine', engine: 'ghostscript' }, 'PdfSeparation.ghostscript');

const runGhostscript = Effect.fnUntraced(function* (ghostscript: Ghostscript, args: readonly string[], inputs: Record.ReadonlyRecord<string, Uint8Array>) {
    const stderr: string[] = [];
    const core = yield* Effect.tryPromise({
        try: () =>
            ghostscript({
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

const readPlates = (outputs: readonly { readonly name: string; readonly bytes: Uint8Array }[], firstPage: number) =>
    Array.getSomes(
        outputs.map(({ name, bytes }) =>
            Option.fromNullishOr(PLATE_FILE.exec(name)?.groups).pipe(
                Option.map(({ page, plate }) => ({
                    pageIndex: firstPage + Number(page) - 2,
                    plate: Option.fromUndefinedOr(plate).pipe(Option.map((plateName) => ({ name: plateName, spot: !PROCESS_PLATES.has(plateName) }))),
                    tiff: bytes,
                })),
            ),
        ),
    );

const readCoverage = (data: Uint8ClampedArray, limit: number) => {
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    const pixels = Math.max(1, data.length / 4);
    const total = Uint16Array.from({ length: data.length / 4 }, (...[, pixel]) => view.getUint8(pixel * 4) + view.getUint8(pixel * 4 + 1) + view.getUint8(pixel * 4 + 2) + view.getUint8(pixel * 4 + 3));
    return {
        channels: Record.map(CHANNELS, (offset) => {
            const plane = data.filter((...[, index]) => index % 4 === offset);
            return { meanPercent: Math.sumPrecise(plane) / pixels / 2.55, maxPercent: plane.reduce((max, value) => Math.max(max, value), 0) / 2.55, areaFraction: plane.filter((value) => value > 0).length / pixels };
        }),
        totalAreaCoverage: { meanPercent: Math.sumPrecise(total) / pixels / 2.55, maxPercent: total.reduce((max, value) => Math.max(max, value), 0) / 2.55, overLimitPixels: total.filter((value) => value > limit * 2.55).length },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSeparation };
