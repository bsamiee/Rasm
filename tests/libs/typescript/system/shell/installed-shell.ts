import { Invocation } from '@rasm/shell/analysis/invocation';
import type { Field } from '@rasm/shell/evaluation/field';
import { Array, Cause, Config, Context, Effect, FileSystem, Function, Layer, Option, Path, Redacted, Schema, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

class InstalledShell extends Context.Service<InstalledShell>()('@rasm/test-shell/installed-shell/InstalledShell', {
    make: Effect.gen(function* () {
        const [fs, path, spawner, searched] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, Config.String('PATH')]);
        const folder = yield* fs.makeTempDirectoryScoped();
        const bin = path.join(folder, 'bin');
        const workspace = path.join(folder, 'workspace');
        yield* fs.makeDirectory(bin);
        yield* fs.makeDirectory(path.join(workspace, 'dir'), { recursive: true });
        yield* Effect.forEach(['a.txt', 'b.txt', '.dot.txt', 'dir/c.txt', 'space name.txt', 'ab'], (name) => fs.writeFileString(path.join(workspace, name), ''), { concurrency: 'unbounded' });
        const locate = (program: string) =>
            Effect.findFirst(path.isAbsolute(program) ? [program] : searched.split(':').map((directory) => path.join(directory, program)), (candidate) => fs.exists(candidate)).pipe(
                Effect.flatMap(Effect.fromOption),
                Effect.mapError((cause) => new Cause.UnknownError(cause, `${program} is on no PATH directory`)),
            );
        yield* Effect.forEach(['cat', 'find'], (name) => Effect.flatMap(locate(name), (file) => fs.symlink(file, path.join(bin, name))), { concurrency: 'unbounded', discard: true });
        const keys = path.join(folder, 'keys');
        yield* fs.makeDirectory(keys);
        const [ssh, sshd, keygen] = yield* Effect.all([locate('ssh'), locate('sshd'), locate('ssh-keygen')]);
        yield* Effect.forEach(['host', 'user'], (name) => spawner.exitCode(ChildProcess.make(keygen, ['-q', '-t', 'ed25519', '-N', '', '-f', path.join(keys, name)])), { concurrency: 'unbounded', discard: true });
        yield* fs.writeFileString(path.join(keys, 'sshd_config'), `HostKey ${keys}/host\nAuthorizedKeysFile ${keys}/user.pub\nStrictModes no\nUsePAM no\nPermitRootLogin yes\nAcceptEnv RECORD\nForceCommand PATH=${bin} /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n`);
        yield* fs.writeFileString(path.join(keys, 'ssh_config'), `ProxyCommand ${sshd} -i -f ${keys}/sshd_config\nIdentityFile ${keys}/user\nIdentitiesOnly yes\nStrictHostKeyChecking no\nUserKnownHostsFile /dev/null\nLogLevel ERROR\nSendEnv RECORD\n`);
        yield* Effect.forEach(
            [
                ['rec', `#!${yield* locate('bash')} -p\nIFS= read -rd '' input\nprintf '%s\\0' "$#" "$PWD" "\${0##*/}" "$@" "$input" >> "$RECORD"\n`],
                ['ssh', `#!/bin/sh\nexec ${ssh} -F ${keys}/ssh_config "$@"\n`],
            ] as const,
            ([name, body]) => Effect.andThen(fs.writeFileString(path.join(bin, name), body), fs.chmod(path.join(bin, name), 0o755)),
            { concurrency: 'unbounded', discard: true },
        );
        const write = Effect.fnUntraced(function* (name: string, body: string) {
            const file = path.join(yield* fs.makeTempDirectoryScoped(), name);
            yield* fs.writeFileString(file, body);
            return file;
        });
        const startup = (program: string, lines: string) => (program.endsWith('zsh') ? Effect.map(write('.zshenv', `${lines}\nPATH=${bin}\n`), (file) => ({ ZDOTDIR: path.dirname(file) })) : Effect.map(write('startup', lines), (file) => ({ BASH_ENV: file })));
        const environment = { PATH: bin, ...(yield* startup('zsh', '')), ...(yield* startup('bash', '')) };
        const run = Effect.fnUntraced(function* (argv: Array.NonEmptyReadonlyArray<CommandLine.Word>, variables: Readonly<Record<string, string>> = {}, cwd?: string) {
            const scratch = yield* fs.makeTempDirectoryScoped();
            const record = path.join(scratch, 'record');
            const head = Array.headNonEmpty(argv);
            const exit = yield* spawner.exitCode(ChildProcess.make(Redacted.isRedacted(head) ? Redacted.value(head) : head, Array.tailNonEmpty(argv), { cwd: cwd ?? scratch, env: { ...environment, HOME: scratch, RECORD: record, ...variables }, extendEnv: false, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }));
            const fields = yield* fs.readFileString(record).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')),
                Effect.map(String.split('\0')),
            );
            return {
                exit,
                records: Array.unfold(0, (index) =>
                    Array.get(fields, index).pipe(
                        Option.filter(String.isNonEmpty),
                        Option.flatMap(decodeCount),
                        Option.map((count) => [{ cwd: fields[index + 1] ?? '', program: fields[index + 2] ?? '', args: fields.slice(index + 3, index + 3 + count), input: fields[index + 3 + count] ?? '' }, index + 4 + count] as const),
                    ),
                ),
            };
        }, Effect.scoped);
        return {
            environment,
            workspace,
            locate,
            run,
            runShell: (program: string, source: string, variables?: Readonly<Record<string, string>>) => Effect.flatMap(locate(program), (binary) => run([binary, '-c', source], variables)),
            startup,
            write,
            covers,
            fits,
            findUnmatched: (recorded: Effect.Success<ReturnType<typeof run>>['records'], analyzed: { readonly candidates: readonly Invocation[]; readonly invocations: readonly Invocation[]; readonly files: ReadonlyMap<string, string> }) =>
                recorded
                    .values()
                    .filter(
                        (record) =>
                            !analyzed.candidates.some(
                                (invocation) =>
                                    invocation.program._tag === 'External' &&
                                    invocation.program.name === record.program &&
                                    Invocation.Host.$match(invocation.host, { Remote: () => true, Local: ({ cwd }) => covers(cwd, record.cwd) || covers(cwd, record.cwd.replace(/^\/private(?=\/(?:tmp|var)\b)/v, '')) }) &&
                                    invocation.words.every(({ node, text }) => !Option.exists(node, ({ parts: [part, ...others] }) => part?.type === 'Lit' && others.length === 0 && /^[\w\-.\/]+$/v.test(part.value) && !Option.contains(text, part.value))) &&
                                    fits(invocation.words.slice(1), record.args) &&
                                    !Option.exists(
                                        Invocation.Stdin.$match(invocation.stdin, {
                                            Inherited: () => Option.some(''),
                                            Closed: () => Option.some(''),
                                            Text: ({ text }) => text,
                                            File: ({ path: { text } }) => Option.flatMap(text, (file) => Option.fromUndefinedOr(analyzed.files.get(file))),
                                            Piped: () =>
                                                Array.findFirst(analyzed.invocations, (other) => other.program._tag === 'Builtin' && other.runs('echo') && other.feeds(invocation)).pipe(
                                                    Option.flatMap(Struct.get('argv')),
                                                    Option.map((argv) => `${argv.slice(1).join(' ')}\n`),
                                                ),
                                        }),
                                        (input) => input !== record.input,
                                    ),
                            ),
                    )
                    .map(({ cwd, program, args, input }) => [cwd, program, ...args, input])
                    .toArray(),
        };
    }),
}) {
    static readonly charsets = { ascii: { LC_ALL: 'C' }, utf8: { LC_ALL: 'C.UTF-8' } } as const;
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCount = Schema.decodeUnknownOption(Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Natural)));

const covers = (field: Field, value: string) =>
    Option.match(field.text, {
        onSome: (text) => text === value,
        onNone: () =>
            value.startsWith(field.prefix) &&
            value.endsWith(field.suffix) &&
            value.length >= field.prefix.length + field.suffix.length &&
            (Option.getOrElse(field.matches(value), Function.constTrue) || (Option.exists(field.matching, (matching) => matching._tag === 'Paths' && matching.unmatched === 'Kept') && field.pieces.map((piece) => (piece._tag === 'Text' || piece._tag === 'Glob' ? piece.text : '')).join('') === value)),
    });
const fits = (words: readonly Pick<Invocation['words'][number], 'field' | 'exact'>[], args: readonly string[]): boolean =>
    Array.match(words, { onEmpty: () => args.length === 0, onNonEmpty: ([{ field, exact }, ...rest]) => (exact ? [1] : Array.range(0, args.length)).some((count) => count <= args.length && args.slice(0, count).every((arg) => covers(field, arg)) && fits(rest, args.slice(count))) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstalledShell };
