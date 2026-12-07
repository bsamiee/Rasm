import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import { Array, Boolean, Context, Effect, Layer, Match, Option, Predicate, Result, Schema } from 'effect';
import { binaryPath, convert, type KuraOptions, type Level } from 'kura-pdf';
import { buildSyntheticCmykProfile, buildSyntheticGrayProfile } from 'pdfnative/tools';
import { PdfDocument } from '#/document';
import { PdfError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type KuraEngineChoice = 'auto' | 'native' | 'wasm';
type ColorStrategy = 'LeaveColorUnchanged' | 'CMYK' | 'RGB' | 'Gray';
type GhostscriptStandard = 'none' | 'pdfx' | 'pdfa-2b';
type SyntheticProfileKind = 'cmyk' | 'gray';

type KuraSharedOptions = Pick<KuraOptions, 'password' | 'convertColors' | 'intent' | 'destProfile' | 'defaultRgb' | 'defaultCmyk' | 'defaultGray' | 'keepSpots' | 'grayToK' | 'rgbGrayToK' | 'inkLimit' | 'outlineFonts' | 'outputCondition' | 'outputConditionInfo' | 'registry' | 'allowVisualRisk'>;

interface ConvertOptions extends KuraSharedOptions {
    readonly level: Level;
    readonly engine?: KuraEngineChoice;
}

interface GhostscriptFs {
    readonly mkdirTree: (path: string) => void;
    readonly writeFile: (path: string, data: Uint8Array) => void;
    readonly readFile: (path: string) => Uint8Array;
    readonly readdir: (path: string) => readonly string[];
    readonly stat: (path: string) => { readonly mode: number };
    readonly isFile: (mode: number) => boolean;
    readonly unlink: (path: string) => void;
}

interface GhostscriptCore {
    readonly FS: GhostscriptFs;
    readonly callMain: (args: readonly string[]) => unknown;
}

type GhostscriptFactory = (options: { readonly wasmBinary: Uint8Array; readonly print: (line: string) => void; readonly printErr: (line: string) => void }) => Promise<GhostscriptCore>;

interface GhostscriptAssets {
    readonly scriptPath: string;
    readonly scriptSource: string;
    readonly wasmBytes: Uint8Array;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TAC_DPI = 150;
const DEFAULT_TAC_LIMIT_PERCENT = 300;
const DEFAULT_SEPARATION_DPI = 150;
const TAC_BLOCK_PIXELS = 4096;
const EMPTY_CHANNEL = { cyan: 0, magenta: 0, yellow: 0, black: 0 } as const;
const PROCESS_PLATE_NAMES = new Set(['Cyan', 'Magenta', 'Yellow', 'Black']);
const INKCOV_LINE_PATTERN = /^\s*(?<cyan>[0-9]+(?:\.[0-9]+)?)\s+(?<magenta>[0-9]+(?:\.[0-9]+)?)\s+(?<yellow>[0-9]+(?:\.[0-9]+)?)\s+(?<black>[0-9]+(?:\.[0-9]+)?)\s+CMYK\s+OK/u;
const TIFFSEP_FILE_PATTERN = /^page-(?<page>\d+)(?:\((?<plate>.+)\))?\.tif$/u;

// --- [MODELS] --------------------------------------------------------------------------

const GhostscriptCoreSchema = Schema.Struct({
    FS: Schema.Struct({
        mkdirTree: Schema.declare(Predicate.isFunction),
        writeFile: Schema.declare(Predicate.isFunction),
        readFile: Schema.declare(Predicate.isFunction),
        readdir: Schema.declare(Predicate.isFunction),
        stat: Schema.declare(Predicate.isFunction),
        isFile: Schema.declare(Predicate.isFunction),
        unlink: Schema.declare(Predicate.isFunction),
    }),
    callMain: Schema.declare(Predicate.isFunction),
});

// --- [SERVICES] ------------------------------------------------------------------------

class PdfSeparation extends Context.Service<PdfSeparation>()('@rasm/pdf/separation/PdfSeparation', {
    make: Effect.gen(function* () {
        const documents = yield* PdfDocument;
        const loadGhostscriptAssets = yield* Effect.cached(readGhostscriptAssets);

        const inkCoverage = Effect.fn('PdfSeparation.inkCoverage')(function* (pdfBytes: Uint8Array) {
            const assets = yield* loadGhostscriptAssets;
            const input = [{ name: '/work/input.pdf', bytes: pdfBytes }];
            const [areaRun, densityRun] = yield* Effect.all([executeGhostscript(assets, ['-q', '-o', '-', '-sDEVICE=inkcov', '/work/input.pdf'], input), executeGhostscript(assets, ['-q', '-o', '-', '-sDEVICE=ink_cov', '/work/input.pdf'], input)], { concurrency: 2 });
            const areaPages = parseInkCoverageLines(areaRun.stdout);
            const densityPages = parseInkCoverageLines(densityRun.stdout);
            return Array.makeBy(Math.max(areaPages.length, densityPages.length), (pageIndex) => ({
                pageIndex,
                areaFraction: areaPages[pageIndex] ?? EMPTY_CHANNEL,
                densityPercent: densityPages[pageIndex] ?? EMPTY_CHANNEL,
            }));
        });

        const measureTac = Effect.fn('PdfSeparation.measureTac')(function* (pdfBytes: Uint8Array, options?: { readonly dpi?: number; readonly limitPercent?: number; readonly pages?: readonly number[]; readonly password?: string }) {
            const dpi = options?.dpi ?? DEFAULT_TAC_DPI;
            const limitPercent = options?.limitPercent ?? DEFAULT_TAC_LIMIT_PERCENT;
            const handle = yield* documents.open(pdfBytes, options?.password === undefined ? undefined : { password: options.password });
            const pageIndices = options?.pages ?? Array.makeBy(handle.pageCount, (index) => index);
            return yield* Effect.forEach(pageIndices, (pageIndex) => measurePageTac(handle, pageIndex, dpi, limitPercent));
        }, Effect.scoped);

        const separatePlates = Effect.fn('PdfSeparation.separatePlates')(function* (pdfBytes: Uint8Array, options?: { readonly dpi?: number; readonly firstPage?: number; readonly lastPage?: number }) {
            const dpi = options?.dpi ?? DEFAULT_SEPARATION_DPI;
            yield* PdfError.ensure(Number.isFinite(dpi) && dpi > 0 && dpi <= 2400, { _tag: 'Geometry', detail: `separation dpi ${dpi} must be in (0, 2400]` }, 'PdfSeparation.separatePlates');
            const assets = yield* loadGhostscriptAssets;
            const pageArgs = [...Option.toArray(Option.fromUndefinedOr(options?.firstPage).pipe(Option.map((first) => `-dFirstPage=${first}`))), ...Option.toArray(Option.fromUndefinedOr(options?.lastPage).pipe(Option.map((last) => `-dLastPage=${last}`)))];
            const run = yield* executeGhostscript(assets, ['-q', '-dNOPAUSE', '-dBATCH', `-r${dpi}`, ...pageArgs, '-sDEVICE=tiffsep', '-sOutputFile=/out/page-%03d.tif', '/work/input.pdf'], [{ name: '/work/input.pdf', bytes: pdfBytes }]);
            return Array.getSomes(run.outputs.map(parsePlateOutput));
        });

        const convertGhostscript = Effect.fn('PdfSeparation.convertGhostscript')(function* (pdfBytes: Uint8Array, options?: { readonly colorStrategy?: ColorStrategy; readonly compatibilityLevel?: '1.4' | '1.5' | '1.6' | '1.7'; readonly standard?: GhostscriptStandard; readonly outputProfile?: Uint8Array }) {
            const assets = yield* loadGhostscriptAssets;
            const standard: GhostscriptStandard = options?.standard ?? 'none';
            const profileOption = Option.fromUndefinedOr(options?.outputProfile);
            const standardArgs = Match.value(standard).pipe(
                Match.when('none', () => []),
                Match.when('pdfx', () => ['-dPDFX']),
                Match.when('pdfa-2b', () => ['-dPDFA=2', '-dPDFACompatibilityPolicy=1']),
                Match.exhaustive,
            );
            const args = [
                '-q',
                '-dNOPAUSE',
                '-dBATCH',
                '-sDEVICE=pdfwrite',
                `-dCompatibilityLevel=${options?.compatibilityLevel ?? '1.6'}`,
                `-sColorConversionStrategy=${options?.colorStrategy ?? 'CMYK'}`,
                '-dProcessColorModel=/DeviceCMYK',
                ...standardArgs,
                ...Option.toArray(profileOption.pipe(Option.as('-sOutputICCProfile=/work/output.icc'))),
                '-sOutputFile=/out/converted.pdf',
                '/work/input.pdf',
            ];
            const run = yield* executeGhostscript(assets, args, [{ name: '/work/input.pdf', bytes: pdfBytes }, ...Option.toArray(profileOption.pipe(Option.map((bytes) => ({ name: '/work/output.icc', bytes }))))]);
            const output = yield* Array.findFirst(run.outputs, (file) => file.name === 'converted.pdf').pipe(Effect.fromOption(() => PdfError.of({ _tag: 'Conversion', engine: 'ghostscript', level: standard, detail: 'ghostscript pdfwrite produced no output file' }, 'PdfSeparation.convertGhostscript')()));
            return output.bytes;
        });

        return { inkCoverage, measureTac, separatePlates, convert: convertWithKura, convertGhostscript, syntheticProfile: buildSyntheticProfile } as const;
    }),
}) {
    // --- [HELPERS]

    static readonly useNativeKura = (choice: KuraEngineChoice): boolean => useNativeKura(choice);

    // --- [LAYERS]

    static readonly layer = Layer.effect(PdfSeparation, PdfSeparation.make);
    static readonly live = PdfSeparation.layer.pipe(Layer.provide(PdfDocument.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byteToPercent = (byteValue: number): number => (byteValue / 255) * 100;
const buildSyntheticProfile = (kind: SyntheticProfileKind): Uint8Array => (kind === 'cmyk' ? buildSyntheticCmykProfile() : buildSyntheticGrayProfile());
const isGhostscriptCore = (value: unknown): value is GhostscriptCore => Schema.is(GhostscriptCoreSchema)(value);
const isGhostscriptFactory = (value: unknown): value is GhostscriptFactory => Predicate.isFunction(value);
const useNativeKura = (choice: KuraEngineChoice): boolean =>
    Match.value(choice).pipe(
        Match.when('native', () => true),
        Match.when('wasm', () => false),
        Match.when('auto', () => binaryPath() !== null),
        Match.exhaustive,
    );

const measurePageTac = (
    handle: {
        readonly render: (pageIndex: number, options?: { readonly dpi?: number; readonly colorspace?: 'rgb' | 'cmyk' | 'gray'; readonly format?: 'png' | 'jpeg' | 'raw'; readonly alpha?: boolean }) => Effect.Effect<{ readonly data: Uint8Array }, PdfError>;
    },
    pageIndex: number,
    dpi: number,
    limitPercent: number,
) => handle.render(pageIndex, { dpi, colorspace: 'cmyk', format: 'raw', alpha: false }).pipe(Effect.map((rendered) => computeTacFromCmykPixels(pageIndex, dpi, limitPercent, rendered.data)));

const readGhostscriptAssets: Effect.Effect<GhostscriptAssets, PdfError> = Effect.gen(function* () {
    const wasmPath = yield* Effect.try({
        try: () => fileURLToPath(import.meta.resolve('@wasm-zoo/ghostscript/gs-core.wasm')),
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to resolve @wasm-zoo/ghostscript WASM path' }, 'PdfSeparation.loadGhostscript'),
    });
    const scriptPath = join(dirname(wasmPath), 'gs-core.js');
    const [scriptSource, wasmBuffer] = yield* Effect.all(
        [
            Effect.tryPromise({ try: () => readFile(scriptPath, 'utf-8'), catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to read gs-core.js' }, 'PdfSeparation.loadGhostscript') }),
            Effect.tryPromise({ try: () => readFile(wasmPath), catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to read gs-core.wasm' }, 'PdfSeparation.loadGhostscript') }),
        ],
        { concurrency: 2 },
    );
    return { scriptPath, scriptSource, wasmBytes: new Uint8Array(wasmBuffer) };
});

const instantiateGhostscriptCore = (assets: GhostscriptAssets, stdout: string[], stderr: string[]): Effect.Effect<GhostscriptCore, PdfError> =>
    Effect.try({
        try: () => {
            const moduleHolder: { exports: unknown } = { exports: {} };
            runInNewContext(assets.scriptSource, { module: moduleHolder, exports: moduleHolder.exports, URL, TextDecoder, TextEncoder, console, process, performance }, { filename: assets.scriptPath });
            return moduleHolder.exports;
        },
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to evaluate gs-core.js module' }, 'PdfSeparation.executeGhostscript'),
    }).pipe(
        Effect.filterOrFail(isGhostscriptFactory, () => PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'gs-core.js did not export createGhostscriptCore factory' }, 'PdfSeparation.executeGhostscript')()),
        Effect.flatMap((factory) =>
            Effect.tryPromise({
                try: () =>
                    factory({
                        wasmBinary: new Uint8Array(assets.wasmBytes),
                        print: (line) => {
                            stdout.push(line);
                        },
                        printErr: (line) => {
                            stderr.push(line);
                        },
                    }),
                catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to instantiate Ghostscript WASM core' }, 'PdfSeparation.executeGhostscript'),
            }),
        ),
        Effect.filterOrFail(isGhostscriptCore, () => PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'Ghostscript WASM core missing FS or callMain' }, 'PdfSeparation.executeGhostscript')()),
    );

const seedVirtualWorkspace = (filesystem: GhostscriptFs, inputs: readonly { readonly name: string; readonly bytes: Uint8Array }[]): void => {
    filesystem.mkdirTree('/work');
    filesystem.mkdirTree('/out');
    inputs.forEach((file) => filesystem.writeFile(file.name, file.bytes));
};

const cleanVirtualDirectory = (filesystem: GhostscriptFs, directory: string): void => {
    Option.liftThrowable(() => filesystem.readdir(directory))().pipe(
        Option.match({
            onNone: () => undefined,
            onSome: (entries) => {
                entries
                    .filter((entry) => entry !== '.' && entry !== '..')
                    .forEach((entry) => {
                        Option.liftThrowable(() => filesystem.unlink(`${directory}/${entry}`))();
                    });
            },
        }),
    );
};

const readVirtualFile = (filesystem: GhostscriptFs, directory: string, name: string): Option.Option<{ readonly name: string; readonly bytes: Uint8Array }> =>
    name === '.' || name === '..'
        ? Option.none()
        : Option.liftThrowable(() => {
              const fullPath = `${directory}/${name}`;
              return filesystem.isFile(filesystem.stat(fullPath).mode) ? Option.some({ name, bytes: new Uint8Array(filesystem.readFile(fullPath)) }) : Option.none<{ readonly name: string; readonly bytes: Uint8Array }>();
          })().pipe(Option.flatten);

const readVirtualDirectoryFiles = (filesystem: GhostscriptFs, directory: string) =>
    Option.liftThrowable(() => filesystem.readdir(directory))().pipe(
        Option.map((entries) => Array.getSomes(entries.map((name) => readVirtualFile(filesystem, directory, name)))),
        Option.getOrElse(() => []),
    );

const invokeGhostscriptMain = (core: GhostscriptCore, args: readonly string[], stderr: readonly string[]): Result.Result<number, PdfError> =>
    Result.try({
        try: () => {
            const returned = core.callMain(args);
            return Predicate.isNumber(returned) ? returned : 0;
        },
        catch: (error) => error,
    }).pipe(
        Result.orElse((error) =>
            Predicate.isObject(error) && Predicate.hasProperty(error, 'status') && Predicate.isNumber(error.status) ? Result.succeed(error.status) : Result.fail(PdfError.of({ _tag: 'Separation', exitCode: -1, detail: stderr.join('\n') || 'Ghostscript invocation aborted' }, 'PdfSeparation.executeGhostscript')(error)),
        ),
    );

const executeGhostscript = Effect.fnUntraced(function* (assets: GhostscriptAssets, args: readonly string[], inputs: readonly { readonly name: string; readonly bytes: Uint8Array }[]) {
    const stdout: string[] = [];
    const stderr: string[] = [];
    const core = yield* Effect.acquireRelease(instantiateGhostscriptCore(assets, stdout, stderr).pipe(Effect.tap((instance) => Effect.sync(() => seedVirtualWorkspace(instance.FS, inputs)))), (instance) =>
        Effect.sync(() => {
            cleanVirtualDirectory(instance.FS, '/work');
            cleanVirtualDirectory(instance.FS, '/out');
        }),
    );
    const exitCode = yield* Effect.fromResult(invokeGhostscriptMain(core, args, stderr));
    yield* PdfError.ensure(exitCode === 0, { _tag: 'Separation', exitCode, detail: stderr.join('\n') || `Ghostscript exited with status ${exitCode}` }, 'PdfSeparation.executeGhostscript');
    return { exitCode, stdout, stderr, outputs: readVirtualDirectoryFiles(core.FS, '/out') };
}, Effect.scoped);

const parseInkCoverageLines = (lines: readonly string[]) =>
    Array.getSomes(
        lines.map((line) =>
            Option.fromNullishOr(INKCOV_LINE_PATTERN.exec(line)?.groups).pipe(
                Option.map((groups) => ({
                    cyan: Number.parseFloat(groups['cyan'] ?? '0'),
                    magenta: Number.parseFloat(groups['magenta'] ?? '0'),
                    yellow: Number.parseFloat(groups['yellow'] ?? '0'),
                    black: Number.parseFloat(groups['black'] ?? '0'),
                })),
            ),
        ),
    );

const parsePlateOutput = (entry: { readonly name: string; readonly bytes: Uint8Array }) =>
    Option.fromNullishOr(TIFFSEP_FILE_PATTERN.exec(entry.name)?.groups).pipe(
        Option.map(({ page, plate }) => {
            const isComposite = plate === undefined;
            const plateName = plate ?? 'Composite';
            return { pageIndex: Math.max(0, Number.parseInt(page ?? '1', 10) - 1), plateName, isComposite, isSpot: !isComposite && !PROCESS_PLATE_NAMES.has(plateName), tiffBytes: entry.bytes };
        }),
    );

const computeTacFromCmykPixels = (pageIndex: number, dpi: number, limitPercent: number, data: Uint8Array) => {
    const pixelCount = Math.floor(data.byteLength / 4);
    const view = new DataView(data.buffer, data.byteOffset, pixelCount * 4);
    const limitByteSum = (limitPercent / 100) * 255;
    const totals = { sumTac: 0, maxTac: 0, overLimit: 0, sumCyan: 0, sumMagenta: 0, sumYellow: 0, sumBlack: 0, maxCyan: 0, maxMagenta: 0, maxYellow: 0, maxBlack: 0 };
    Array.makeBy(Math.ceil(pixelCount / TAC_BLOCK_PIXELS), (blockIndex) => blockIndex).forEach((blockIndex) => {
        const startPixel = blockIndex * TAC_BLOCK_PIXELS;
        Array.makeBy(Math.min(TAC_BLOCK_PIXELS, pixelCount - startPixel), (offset) => (startPixel + offset) * 4).forEach((byteOffset) => {
            const word = view.getUint32(byteOffset, false);
            const cyanByte = (word >>> 24) & 0xff;
            const magentaByte = (word >>> 16) & 0xff;
            const yellowByte = (word >>> 8) & 0xff;
            const blackByte = word & 0xff;
            const tac = cyanByte + magentaByte + yellowByte + blackByte;
            totals.sumTac += tac;
            totals.maxTac = Math.max(totals.maxTac, tac);
            totals.overLimit += tac > limitByteSum ? 1 : 0;
            totals.sumCyan += cyanByte;
            totals.sumMagenta += magentaByte;
            totals.sumYellow += yellowByte;
            totals.sumBlack += blackByte;
            totals.maxCyan = Math.max(totals.maxCyan, cyanByte);
            totals.maxMagenta = Math.max(totals.maxMagenta, magentaByte);
            totals.maxYellow = Math.max(totals.maxYellow, yellowByte);
            totals.maxBlack = Math.max(totals.maxBlack, blackByte);
        });
    });
    const divisor = Math.max(1, pixelCount);
    const maxTacPercent = byteToPercent(totals.maxTac);
    return {
        pageIndex,
        dpi,
        limitPercent,
        maxTacPercent,
        meanTacPercent: byteToPercent(totals.sumTac / divisor),
        overLimitPixelCount: totals.overLimit,
        totalPixels: pixelCount,
        overLimitRatio: totals.overLimit / divisor,
        exceedsLimit: maxTacPercent > limitPercent,
        channelMeanPercent: { cyan: byteToPercent(totals.sumCyan / divisor), magenta: byteToPercent(totals.sumMagenta / divisor), yellow: byteToPercent(totals.sumYellow / divisor), black: byteToPercent(totals.sumBlack / divisor) },
        channelMaxPercent: { cyan: byteToPercent(totals.maxCyan), magenta: byteToPercent(totals.maxMagenta), yellow: byteToPercent(totals.maxYellow), black: byteToPercent(totals.maxBlack) },
    };
};

const convertWithKura = Effect.fn('PdfSeparation.convert')(function* (pdfBytes: Uint8Array, options: ConvertOptions) {
    const { level, engine, ...kuraOptions } = options;
    const result = yield* Boolean.match(useNativeKura(engine ?? 'auto'), {
        onTrue: () => Effect.tryPromise({ try: () => convert(pdfBytes, level, kuraOptions), catch: PdfError.of({ _tag: 'Conversion', engine: 'kura-pdf', level, detail: `conversion to ${level} failed` }, 'PdfSeparation.convert') }),
        onFalse: () => Effect.tryPromise({ try: () => import('kura-pdf-wasm').then((wasm) => wasm.convert(pdfBytes, level, kuraOptions)), catch: PdfError.of({ _tag: 'Conversion', engine: 'kura-pdf-wasm', level, detail: `conversion to ${level} failed` }, 'PdfSeparation.convert') }),
    });
    return { pdf: new Uint8Array(result.pdf), level: result.level, engine: result.engine, issues: result.issues.map(({ code, detail, fixed }) => ({ code, detail, fixed })) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSeparation };
