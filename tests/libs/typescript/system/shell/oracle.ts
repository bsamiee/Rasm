import { layer } from '@effect/platform-node/NodeServices';
import { Invocation } from '@rasm/shell/analysis/invocation';
import { Array, Cause, Config, Context, Effect, FileSystem, Layer, Option, Path, Redacted, Schema, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Recorded = { readonly cwd: string; readonly program: string; readonly args: readonly string[]; readonly input: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const fixture = ['a.txt', 'b.txt', '.dot.txt', 'dir/c.txt', 'space name.txt', 'ab'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Count = Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Natural));

// --- [OPERATIONS] ----------------------------------------------------------------------

const covers = (field: Invocation['words'][number]['field'], value: string) => Option.getOrElse(field.matches(value), () => value.startsWith(field.prefix) && value.endsWith(field.suffix) && value.length >= field.prefix.length + field.suffix.length);

const argumentsMatch = (words: Invocation['words'], args: readonly string[]): boolean =>
    Array.match(words, {
        onEmpty: () => args.length === 0,
        onNonEmpty: ([word, ...rest]) =>
            !word.node.pipe(
                Option.flatMap(({ parts }) =>
                    Array.match(parts, {
                        onEmpty: Option.none,
                        onNonEmpty: ([first, ...tail]) => Option.liftPredicate(first.type === 'Lit' ? first.value : '', (text) => tail.length === 0 && /^[a-zA-Z0-9_./-]+$/u.test(text)),
                    }),
                ),
                Option.exists((text) => !Option.contains(word.text, text)),
            ) && (word.exact ? Option.exists(Array.head(args), (arg) => covers(word.field, arg) && argumentsMatch(rest, args.slice(1))) : Array.range(0, args.length).some((count) => args.slice(0, count).every((arg) => covers(word.field, arg)) && argumentsMatch(rest, args.slice(count)))),
    });

const records = (fields: readonly string[]): readonly Recorded[] =>
    Array.head(fields).pipe(
        Option.filter(String.isNonEmpty),
        Option.flatMap(Schema.decodeUnknownOption(Count)),
        Option.match({ onNone: () => [], onSome: (count) => [{ cwd: fields[1] ?? '', program: fields[2] ?? '', args: fields.slice(3, 3 + count), input: fields[3 + count] ?? '' }, ...records(fields.slice(4 + count))] }),
    );

// --- [SERVICES] ------------------------------------------------------------------------

class Oracle extends Context.Service<Oracle>()('@rasm/test-shell/oracle', {
    make: Effect.gen(function* () {
        const [fs, path, spawner, searched] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, Config.String('PATH')]);
        const folder = yield* fs.makeTempDirectoryScoped();
        const bin = path.join(folder, 'bin');
        const files = path.join(folder, 'fixture');
        yield* fs.makeDirectory(bin);
        yield* fs.makeDirectory(path.join(files, 'dir'), { recursive: true });
        yield* Effect.forEach(fixture, (name) => fs.writeFileString(path.join(files, name), ''), { concurrency: 'unbounded' });
        yield* Effect.forEach(
            [
                ['rec', `#!/bin/sh\nt=$(/usr/bin/mktemp) || exit 1\n{ printf '%s\\0' "$#" "$PWD" "\${0##*/}" "$@"; /bin/cat; printf '\\0'; } > "$t"\n/bin/cat "$t" >> "$RECORD"\n/bin/rm -f "$t"\n`],
                ['ssh', '#!/bin/sh\nshift\nexec /bin/sh -c "$*"\n'],
            ] as const,
            ([name, body]) => Effect.andThen(fs.writeFileString(path.join(bin, name), body), fs.chmod(path.join(bin, name), 0o755)),
            { concurrency: 'unbounded' },
        );
        const zshenv = Effect.fnUntraced(function* (lines: string) {
            const home = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(home, '.zshenv'), `${lines}\nPATH=${bin}\n`);
            return home;
        });
        const written = Effect.fnUntraced(function* (lines: string) {
            const file = path.join(yield* fs.makeTempDirectoryScoped(), 'startup');
            yield* fs.writeFileString(file, lines);
            return file;
        });
        const environment = { PATH: bin, ZDOTDIR: yield* zshenv(''), BASH_ENV: yield* written('') };
        const located = (program: string) =>
            Effect.findFirst(path.isAbsolute(program) ? [program] : searched.split(':').map((directory) => path.join(directory, program)), (candidate) => fs.exists(candidate)).pipe(
                Effect.flatMap(Effect.fromOption),
                Effect.mapError((cause) => new Cause.UnknownError(cause, `${program} is on no PATH directory`)),
            );
        const run = Effect.fnUntraced(function* (argv: Array.NonEmptyReadonlyArray<CommandLine.Word>, given: Readonly<Record<string, string>> = {}, cwd?: string) {
            const scratch = yield* fs.makeTempDirectoryScoped();
            const record = path.join(scratch, 'record');
            const head = Array.headNonEmpty(argv);
            const exit = yield* spawner.exitCode(ChildProcess.make(Redacted.isRedacted(head) ? Redacted.value(head) : head, Array.tailNonEmpty(argv), { cwd: cwd ?? scratch, env: { ...environment, HOME: scratch, RECORD: record, ...given }, extendEnv: false, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }));
            const output = yield* Effect.flatMap(fs.exists(record), (present) => (present ? fs.readFileString(record) : Effect.succeed('')));
            return { exit, records: records(output.split('\0')) };
        }, Effect.scoped);
        return {
            environment,
            fixture: files,
            located,
            run,
            shell: (program: string, source: string, given?: Readonly<Record<string, string>>) => Effect.flatMap(located(program), (binary) => run([binary, '-c', source], given)),
            written,
            zshenv,
            unmatched: (recorded: readonly Recorded[], walked: { readonly candidates: readonly Invocation[]; readonly leaves: readonly Invocation[]; readonly files: ReadonlyMap<string, string> }) =>
                recorded
                    .filter(
                        (record) =>
                            !walked.candidates.some(
                                (invocation) =>
                                    invocation.program._tag === 'External' &&
                                    invocation.program.name === record.program &&
                                    Invocation.Place.$match(invocation.place, {
                                        Remote: () => true,
                                        Local: ({ cwd }) => Option.isSome(cwd.text) && (covers(cwd, record.cwd) || covers(cwd, record.cwd.replace(/^\/private(?=\/(?:tmp|var)\b)/u, ''))),
                                    }) &&
                                    argumentsMatch(invocation.words.slice(1), record.args) &&
                                    !Option.exists(
                                        Invocation.Stdin.$match(invocation.stdin, {
                                            Inherited: () => Option.some(''),
                                            Closed: () => Option.some(''),
                                            Text: ({ text }) => text,
                                            File: ({ path: { text } }) => Option.flatMap(text, (file) => Option.fromUndefinedOr(walked.files.get(file))),
                                            Piped: () =>
                                                Array.findFirst(walked.leaves, (other) => other.program._tag === 'Builtin' && other.runs('echo') && other.feeds(invocation)).pipe(
                                                    Option.flatMap(Struct.get('argv')),
                                                    Option.map((argv) => `${argv.slice(1).join(' ')}\n`),
                                                ),
                                        }),
                                        (input) => input !== record.input,
                                    ),
                            ),
                    )
                    .map(({ cwd, program, args, input }) => [cwd, program, ...args, input]),
        };
    }),
}) {
    static readonly charsets = { ascii: { LC_ALL: 'C' }, utf8: { LC_ALL: 'C.UTF-8' } } as const;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const oracleLayer = Oracle.make.pipe(Layer.effect(Oracle), Layer.provideMerge(layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Oracle, oracleLayer };
