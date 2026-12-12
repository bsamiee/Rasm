import { Array, Context, Effect, FileSystem, Layer, Match, Option, Path, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { binaryPath, type KuraOptions } from 'kura-pdf';
import { Kura } from '#/conformance/kura';
import type { Standard } from '#/conformance/standard';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Native = NonNullable<Parameters<Kura['Service']['convert']>[2]> & Pick<KuraOptions, 'fontFolder' | 'imageMaxPpi'>;

type Engine = ReturnType<typeof Kura.make<Native>>;

// --- [MODELS] --------------------------------------------------------------------------

const Line = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

// --- [SERVICES] ------------------------------------------------------------------------

class KuraNative extends Context.Service<KuraNative, Engine & { readonly recognize: (bytes: Uint8Array, target: Standard, options?: Native & { readonly engine?: string }) => ReturnType<Engine['convert']> }>()('@rasm/pdf/conformance/kura-native.node/KuraNative') {
    static readonly layer = Layer.effectContext(
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const path = yield* Path.Path;
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const binary = Option.fromNullOr(binaryPath());
            const engine = Kura.make<Native & Pick<KuraOptions, 'ocr' | 'ocrEngine'>>(
                Effect.fnUntraced(function* (input, level, { vars = {}, profile, ...options }) {
                    const program = yield* Effect.fromOption(binary, () => PdfError.of({ _tag: 'Unavailable' }, 'kura binary'));
                    const staging = PdfError.from({ _tag: 'Engine', engine: 'kura' }, program);
                    const folder = yield* fs.makeTempDirectoryScoped().pipe(Effect.mapError(staging));
                    const write = (name: string, bytes: Uint8Array) => fs.writeFile(path.join(folder, name), bytes).pipe(Effect.as(path.join(folder, name)), Effect.mapError(staging));
                    const settings: Record.ReadonlyRecord<string, unknown> = { ...options, ...Record.getSomes({ profile: Option.map(Option.fromUndefinedOr(profile), (text) => new TextEncoder().encode(text)) }) };
                    const switches = yield* Effect.forEach(Record.toEntries(settings), ([key, value]) => {
                        const flag = `--${String.kebabCase(key)}`;
                        return Match.value(value).pipe(
                            Match.when(true, () => Effect.succeed([flag])),
                            Match.when(Predicate.isUint8Array, (bytes) => write(key, bytes).pipe(Effect.map((file) => [flag, file]))),
                            Match.when(Predicate.isString, (text) => Effect.succeed([flag, text])),
                            Match.when(Predicate.isNumber, (number) => Effect.succeed([flag, `${number}`])),
                            Match.when(Predicate.isTupleOfAtLeast(1), (items) => Effect.succeed([flag, Array.join(items.filter(Predicate.isString), ',')])),
                            Match.orElse(() => Effect.succeed(Array.empty<string>())),
                        );
                    });
                    const output = options.check === true ? Option.none() : Option.some(path.join(folder, 'output.pdf'));
                    const args = [...Option.match(level, { onNone: () => [], onSome: (target) => ['--level', target] }), ...switches.flat(), ...Record.collect(vars, (name, value) => ['--var', `${name}=${value}`]).flat(), yield* write('input.pdf', input), ...Option.toArray(output)];
                    const subject = CommandLine.display([program, ...args]);
                    const failed = PdfError.from({ _tag: 'Engine', engine: 'kura' }, subject);
                    const handle = yield* spawner.spawn(ChildProcess.make(program, args, { cwd: folder, stdin: 'ignore' })).pipe(Effect.mapError(failed));
                    const [stdout, stderr, code] = yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' }).pipe(Effect.mapError(failed));
                    const report = yield* Effect.fromOption(
                        Array.findFirst(String.split(stdout, '\n'), (line) => Schema.decodeOption(Line)(line)),
                        () => PdfError.of({ _tag: 'Exit', engine: 'kura', code }, subject, stderr),
                    );
                    const pdf = yield* output.pipe(
                        Option.map((file) => Effect.when(fs.readFile(file), fs.exists(file))),
                        Effect.transposeOption,
                        Effect.mapBoth({ onSuccess: Option.flatten, onFailure: failed }),
                    );
                    return { ...report, ...Record.getSomes({ pdf }) };
                }),
            );
            return Context.make(Kura, engine).pipe(
                Context.add(KuraNative, {
                    ...engine,
                    recognize: (bytes, target, options = {}) => engine.convert(bytes, Option.some(target), { ...Struct.renameKeys(options, { engine: 'ocrEngine' }), ocr: true }),
                }),
            );
        }),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { KuraNative };
