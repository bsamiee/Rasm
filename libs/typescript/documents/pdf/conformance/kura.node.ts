import { Array, Effect, FileSystem, Layer, Match, Option, Path, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { binaryPath } from 'kura-pdf';
import { Kura } from '#/conformance/kura';
import { PdfError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Line = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

// --- [COMPOSITION] ---------------------------------------------------------------------

const KuraNative = Layer.effect(
    Kura,
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const path = yield* Path.Path;
        const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
        const binary = Option.fromNullOr(binaryPath());
        return Kura.make(
            Effect.fnUntraced(function* (input, level, { vars = {}, profile, ...options }) {
                const program = yield* Effect.fromOption(binary).pipe(Effect.mapError(PdfError.of({ _tag: 'Unavailable' }, 'kura binary')));
                const staging = PdfError.of({ _tag: 'Engine', engine: 'kura' }, program);
                const folder = yield* fs.makeTempDirectoryScoped().pipe(Effect.mapError(staging));
                const write = (name: string, bytes: Uint8Array) => fs.writeFile(path.join(folder, name), bytes).pipe(Effect.as(path.join(folder, name)), Effect.mapError(staging));
                const settings: Record.ReadonlyRecord<string, unknown> = { ...Struct.omit(options, ['now']), ...Record.getSomes({ profile: Option.map(Option.fromUndefinedOr(profile), (text) => new TextEncoder().encode(text)) }) };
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
                const output = Option.liftPredicate(path.join(folder, 'output.pdf'), () => options.check !== true);
                const args = [...Option.match(level, { onNone: () => [], onSome: (target) => ['--level', target] }), ...switches.flat(), ...Record.collect(vars, (name, value) => ['--var', `${name}=${value}`]).flat(), yield* write('input.pdf', input), ...Option.toArray(output)];
                const subject = CommandLine.display([program, ...args]);
                const engine = PdfError.of({ _tag: 'Engine', engine: 'kura' }, subject);
                const handle = yield* spawner.spawn(ChildProcess.make(program, args, { cwd: folder, stdin: 'ignore' })).pipe(Effect.mapError(engine));
                const [stdout, stderr, code] = yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' }).pipe(Effect.mapError(engine));
                const report = yield* Effect.fromOption(Array.findFirst(String.split(stdout, '\n'), (line) => Schema.decodeOption(Line)(line))).pipe(Effect.mapError(() => PdfError.of({ _tag: 'Exit', engine: 'kura', code }, subject)(stderr)));
                const pdf = yield* output.pipe(
                    Option.map((file) => Effect.when(fs.readFile(file), fs.exists(file))),
                    Effect.transposeOption,
                    Effect.mapBoth({ onSuccess: Option.flatten, onFailure: engine }),
                );
                return { ...report, ...Record.getSomes({ pdf }) };
            }),
        );
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { KuraNative };
