import { layer } from '@effect/platform-node/NodeServices';
import type { Invocation } from '@rasm/shell/invocation';
import { Array, Cause, Config, Context, Effect, Equal, FileSystem, Layer, Match, Option, Path, Redacted, Schema, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const fixture = ['a.txt', 'b.txt', '.dot.txt', 'dir/c.txt', 'space name.txt', 'ab'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Count = Schema.NumberFromString.check(Schema.isInt(), Schema.isGreaterThanOrEqualTo(0));

// --- [OPERATIONS] ----------------------------------------------------------------------

const records = (fields: readonly string[]): readonly { readonly cwd: string; readonly program: string; readonly args: readonly string[]; readonly input: string }[] =>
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
            unmatched: (recorded: ReturnType<typeof records>, walked: { readonly invocations: readonly Invocation[]; readonly leaves: readonly Invocation[]; readonly files: ReadonlyMap<string, string> }) => {
                const expected = walked.invocations.flatMap((invocation) =>
                    Match.value(invocation.program).pipe(
                        Match.tag('External', ({ name }) => [
                            {
                                name,
                                words: invocation.words.slice(1),
                                input: Match.valueTags(invocation.stdin, {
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
                            },
                        ]),
                        Match.orElse(() => []),
                    ),
                );
                return recorded
                    .filter(
                        (record) =>
                            !expected.some(
                                ({ name, words, input }) =>
                                    name === record.program &&
                                    (!words.every(Struct.get('exact')) || words.length === record.args.length) &&
                                    Array.zipWith(words, record.args, ({ field }, arg) => Option.isNone(field.text) || Equal.equals(field.text, Option.some(arg))).every(Boolean) &&
                                    !Option.exists(input, (text) => text !== record.input),
                            ),
                    )
                    .map(({ program, args, input }) => [program, ...args, input]);
            },
        };
    }),
}) {
    static readonly charsets = { ascii: { LC_ALL: 'C' }, utf8: { LC_ALL: 'C.UTF-8' } } as const;
    static readonly layer = this.make.pipe(Layer.effect(this), Layer.provideMerge(layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Oracle };
