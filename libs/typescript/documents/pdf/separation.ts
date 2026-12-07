import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Script } from 'node:vm';
import { Array, Context, Effect, Layer, Match, Option, Predicate, Result, Schema } from 'effect';
import { buildSyntheticCmykProfile, buildSyntheticGrayProfile } from 'pdfnative/tools';
import { PdfDocument } from '#/document';
import { PdfError } from '#/error';
import { Kura } from '#/kura';

// --- [TYPES] ---------------------------------------------------------------------------

type ColorStrategy = 'LeaveColorUnchanged' | 'CMYK' | 'RGB' | 'Gray';
type GhostscriptStandard = 'none' | 'pdfx' | 'pdfa-1b' | 'pdfa-2b' | 'pdfa-3b';
type SyntheticProfileKind = 'cmyk' | 'gray';
type PdfHandle = Effect.Success<ReturnType<PdfDocument['Service']['open']>>;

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
    readonly script: Script;
    readonly wasmModule: WebAssembly.Module;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TAC_DPI = 150;
const DEFAULT_TAC_LIMIT_PERCENT = 300;
const DEFAULT_SEPARATION_DPI = 150;
const EMPTY_CHANNEL = { cyan: 0, magenta: 0, yellow: 0, black: 0 } as const;
const PROCESS_PLATE_NAMES = new Set(['Cyan', 'Magenta', 'Yellow', 'Black']);
const INKCOV_LINE_PATTERN = /^\s*(?<cyan>[0-9]+(?:\.[0-9]+)?)\s+(?<magenta>[0-9]+(?:\.[0-9]+)?)\s+(?<yellow>[0-9]+(?:\.[0-9]+)?)\s+(?<black>[0-9]+(?:\.[0-9]+)?)\s+CMYK\s+OK/u;
const TIFFSEP_FILE_PATTERN = /^page-(?<page>\d+)(?:\((?<plate>.+)\))?\.tif$/u;

// --- [SERVICES] ------------------------------------------------------------------------

class PdfSeparation extends Context.Service<PdfSeparation>()('@rasm/pdf/separation/PdfSeparation', {
    make: Effect.gen(function* () {
        const documents = yield* PdfDocument;
        const kura = yield* Kura.make;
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
            const handle = yield* documents.open(pdfBytes, { password: options?.password });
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
            const colorStrategy: ColorStrategy = options?.colorStrategy ?? 'CMYK';
            const compatibilityLevel = options?.compatibilityLevel ?? (standard === 'pdfa-1b' ? '1.4' : '1.6');
            const profileOption = Option.fromUndefinedOr(options?.outputProfile);
            const processColorModelArgs = Match.value(colorStrategy).pipe(
                Match.when('CMYK', () => ['-dProcessColorModel=/DeviceCMYK']),
                Match.when('RGB', () => ['-dProcessColorModel=/DeviceRGB']),
                Match.when('Gray', () => ['-dProcessColorModel=/DeviceGray']),
                Match.when('LeaveColorUnchanged', () => []),
                Match.exhaustive,
            );
            const standardArgs = Match.value(standard).pipe(
                Match.when('none', () => []),
                Match.when('pdfx', () => ['-dPDFX']),
                Match.when('pdfa-1b', () => ['-dPDFA=1', '-dPDFACompatibilityPolicy=1']),
                Match.when('pdfa-2b', () => ['-dPDFA=2', '-dPDFACompatibilityPolicy=1']),
                Match.when('pdfa-3b', () => ['-dPDFA=3', '-dPDFACompatibilityPolicy=1']),
                Match.exhaustive,
            );
            const args = [
                '-q',
                '-dNOPAUSE',
                '-dBATCH',
                '-sDEVICE=pdfwrite',
                `-dCompatibilityLevel=${compatibilityLevel}`,
                `-sColorConversionStrategy=${colorStrategy}`,
                ...processColorModelArgs,
                ...standardArgs,
                ...Option.toArray(profileOption.pipe(Option.as('-sOutputICCProfile=/work/output.icc'))),
                '-sOutputFile=/out/converted.pdf',
                '/work/input.pdf',
            ];
            const run = yield* executeGhostscript(assets, args, [{ name: '/work/input.pdf', bytes: pdfBytes }, ...Option.toArray(profileOption.pipe(Option.map((bytes) => ({ name: '/work/output.icc', bytes }))))]);
            const output = yield* Array.findFirst(run.outputs, (file) => file.name === 'converted.pdf').pipe(Effect.fromOption(() => PdfError.of({ _tag: 'Conversion', engine: 'ghostscript', level: standard, detail: 'ghostscript pdfwrite produced no output file' }, 'PdfSeparation.convertGhostscript')()));
            return output.bytes;
        });

        return { inkCoverage, measureTac, separatePlates, convert: kura.convert, convertGhostscript, syntheticProfile: buildSyntheticProfile } as const;
    }),
}) {
    // --- [LAYERS]

    static readonly layer = Layer.effect(PdfSeparation, PdfSeparation.make);
    static readonly live = PdfSeparation.layer.pipe(Layer.provide(PdfDocument.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byteToPercent = (byteValue: number): number => (byteValue / 255) * 100;
const buildSyntheticProfile = (kind: SyntheticProfileKind): Uint8Array => (kind === 'cmyk' ? buildSyntheticCmykProfile() : buildSyntheticGrayProfile());
const checkGhostscriptCore = Schema.is(
    Schema.Struct({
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
    }),
);
const isGhostscriptCore = (value: unknown): value is GhostscriptCore => checkGhostscriptCore(value);
const isGhostscriptFactory = (value: unknown): value is GhostscriptFactory => Predicate.isFunction(value);

const measurePageTac = (handle: PdfHandle, pageIndex: number, dpi: number, limitPercent: number) => handle.render(pageIndex, { dpi, colorspace: 'cmyk', format: 'raw', alpha: false }).pipe(Effect.map((rendered) => computeTacFromCmykPixels(pageIndex, dpi, limitPercent, rendered.data)));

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
    const script = yield* Effect.try({
        try: () => new Script(scriptSource, { filename: scriptPath }),
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to compile gs-core.js script' }, 'PdfSeparation.loadGhostscript'),
    });
    const wasmModule = yield* Effect.tryPromise({
        try: () => WebAssembly.compile(new Uint8Array(wasmBuffer)),
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to compile gs-core.wasm module' }, 'PdfSeparation.loadGhostscript'),
    });
    return { script, wasmModule };
});

const createSandboxWebAssembly = (wasmModule: WebAssembly.Module) => ({
    Module: WebAssembly.Module,
    Instance: WebAssembly.Instance,
    Memory: WebAssembly.Memory,
    Table: WebAssembly.Table,
    Global: WebAssembly.Global,
    CompileError: WebAssembly.CompileError,
    LinkError: WebAssembly.LinkError,
    RuntimeError: WebAssembly.RuntimeError,
    validate: WebAssembly.validate,
    compile: WebAssembly.compile,
    instantiate: (_binary: BufferSource, imports?: WebAssembly.Imports) => WebAssembly.instantiate(wasmModule, imports).then((instance) => ({ instance, module: wasmModule })),
});

const instantiateGhostscriptCore = (assets: GhostscriptAssets, stdout: string[], stderr: string[]): Effect.Effect<GhostscriptCore, PdfError> =>
    Effect.try({
        try: () => {
            const moduleHolder: { exports: unknown } = { exports: {} };
            assets.script.runInNewContext({
                module: moduleHolder,
                exports: moduleHolder.exports,
                URL,
                TextDecoder,
                TextEncoder,
                console,
                process,
                performance,
                WebAssembly: createSandboxWebAssembly(assets.wasmModule),
            });
            return moduleHolder.exports;
        },
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to evaluate gs-core.js module' }, 'PdfSeparation.executeGhostscript'),
    }).pipe(
        Effect.filterOrFail(isGhostscriptFactory, () => PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'gs-core.js did not export createGhostscriptCore factory' }, 'PdfSeparation.executeGhostscript')()),
        Effect.flatMap((factory) =>
            Effect.tryPromise({
                try: () =>
                    factory({
                        wasmBinary: new Uint8Array(0),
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
    const byteLength = pixelCount * 4;
    const view = new DataView(data.buffer, data.byteOffset, byteLength);
    const limitByteSum = (limitPercent / 100) * 255;
    const totals = { sumTac: 0, maxTac: 0, overLimit: 0, sumCyan: 0, sumMagenta: 0, sumYellow: 0, sumBlack: 0, maxCyan: 0, maxMagenta: 0, maxYellow: 0, maxBlack: 0 };
    for (let byteOffset = 0; byteOffset < byteLength; byteOffset += 4) {
        const cyanByte = view.getUint8(byteOffset);
        const magentaByte = view.getUint8(byteOffset + 1);
        const yellowByte = view.getUint8(byteOffset + 2);
        const blackByte = view.getUint8(byteOffset + 3);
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
    }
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSeparation };
