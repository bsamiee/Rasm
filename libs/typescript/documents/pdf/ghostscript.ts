import type { MainModule } from '@u1f992/gs-wasm';
import { Effect, Match, MutableRef, Option, Predicate, Record, Result, Schema } from 'effect';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Parameter = number | boolean | string | { readonly name: string } | { readonly file: Uint8Array };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { input: '/input', output: '/output' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Listing = Schema.Array(Schema.String);

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = Effect.fn('Ghostscript.run')(function* ({
    device,
    input,
    output,
    parameters = {},
}: {
    readonly device: 'tiffsep' | 'tiffsep1' | 'psdcmyk' | 'psdcmyk16' | 'pdfwrite' | 'ps2write' | 'eps2write' | 'bbox';
    readonly input: Uint8Array;
    readonly output: string;
    readonly parameters?: Readonly<Record<string, Parameter>>;
}) {
    const subject = `ghostscript ${device}`;
    const decoder = { stdout: new TextDecoder(), stderr: new TextDecoder() };
    const log = { stdout: MutableRef.make(''), stderr: MutableRef.make('') };
    const module = MutableRef.make(Option.none<MainModule>());
    const { main } = yield* Effect.tryPromise({ try: () => import('@u1f992/gs-wasm'), catch: PdfError.of({ _tag: 'Unavailable' }, '@u1f992/gs-wasm') });
    const files = Record.filterMap(parameters, (value) => (Predicate.hasProperty(value, 'file') ? Result.succeed(value.file) : Result.failVoid));
    const switches = Record.collect(parameters, (key, value: Parameter) =>
        Match.value(value).pipe(
            Match.when(Predicate.isString, (text) => `-s${key}=${text}`),
            Match.when(Predicate.isNumber, (number) => `-d${key}=${number}`),
            Match.when(Predicate.isBoolean, (flag) => `-d${key}=${flag}`),
            Match.when(Predicate.hasProperty('name'), ({ name }) => `-d${key}=/${name}`),
            Match.when(Predicate.hasProperty('file'), () => `-s${key}=/${key}`),
            Match.exhaustive,
        ),
    );
    const code = yield* Effect.tryPromise({
        try: () =>
            main(['-q', '-dBATCH', '-dNOPAUSE', `-sDEVICE=${device}`, ...switches, `-sOutputFile=${ROOT.output}/${output}`, ROOT.input], (instance, gs) => {
                MutableRef.set(module, Option.some(gs));
                gs.FS.mkdirTree(ROOT.output);
                gs.FS.writeFile(ROOT.input, input);
                Record.toEntries(files).forEach(([key, bytes]) => {
                    gs.FS.writeFile(`/${key}`, bytes);
                });
                instance.setStdio(
                    null,
                    (chunk) => {
                        MutableRef.update(log.stdout, (text) => text + decoder.stdout.decode(chunk, { stream: true }));
                        return chunk.length;
                    },
                    (chunk) => {
                        MutableRef.update(log.stderr, (text) => text + decoder.stderr.decode(chunk, { stream: true }));
                        return chunk.length;
                    },
                );
            }),
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript' }, subject),
    });
    yield* Effect.when(log.stderr.pipe(MutableRef.get, PdfError.of({ _tag: 'Exit', engine: 'ghostscript', code }, subject)), Effect.succeed(code !== 0));
    const gs = yield* module.pipe(MutableRef.get, Effect.fromOption, Effect.mapError(PdfError.of({ _tag: 'Engine', engine: 'ghostscript' }, subject)));
    const names = yield* Schema.decodeUnknownEffect(Listing)(gs.FS.readdir(ROOT.output)).pipe(Effect.orDie);
    return {
        files: Record.fromIterableWith(
            names.filter((name) => name !== '.' && name !== '..'),
            (name) => [name, gs.FS.readFile(`${ROOT.output}/${name}`)],
        ),
        stdout: MutableRef.get(log.stdout),
        stderr: MutableRef.get(log.stderr),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ghostscript = { run } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ghostscript };
