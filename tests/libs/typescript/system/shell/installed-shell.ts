import { delimiter } from 'node:path';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import type { Field } from '@rasm/shell/evaluation/field';
import { Array, Cause, Config, Context, Effect, FileSystem, Function, Layer, Match, Option, Path, Result, Schema, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

class InstalledShell extends Context.Service<InstalledShell>()('@rasm/test-shell/installed-shell/InstalledShell', {
    make: Effect.fnUntraced(function* (environment: { readonly PATH: string } & Readonly<Record<string, string>>) {
        const [{ fs, path, locate, write, startup }, spawner] = yield* Effect.all([shellFiles, ChildProcessSpawner.ChildProcessSpawner]);

        // --- [WORKSPACE]

        const home = yield* fs.makeTempDirectoryScoped();
        const workspace = path.join(home, 'workspace');
        yield* fs.makeDirectory(path.join(workspace, 'dir'), { recursive: true });
        yield* Effect.forEach(['a.txt', 'b.txt', '.dot.txt', 'dir/c.txt', 'space name.txt', 'ab'], (name) => write(workspace, name, ''), { concurrency: 'unbounded', discard: true });

        // --- [RECORDING]

        const run = Effect.fnUntraced(function* ([binary, ...args]: readonly [string, ...CommandLine.Word[]], variables: Readonly<Record<string, string>> = {}, cwd?: string) {
            const scratch = yield* fs.makeTempDirectoryScoped();
            const record = path.join(scratch, 'record');
            const exit = yield* spawner.exitCode(ChildProcess.make(binary, args, { cwd: cwd ?? scratch, env: { ...environment, HOME: scratch, RECORD: record, ...variables }, extendEnv: false, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }));
            const fields = yield* fs.readFileString(record).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')),
                Effect.map(String.split('\0')),
            );
            const records = Array.unfold(0, (index) =>
                Option.map(
                    Option.liftPredicate(index, (offset) => offset < fields.length - 1),
                    (offset) => {
                        const end = offset + 3 + decodeCount(Array.getUnsafe(fields, offset));
                        return [{ cwd: Array.getUnsafe(fields, offset + 1), program: Array.getUnsafe(fields, offset + 2), args: fields.slice(offset + 3, end), input: Array.getUnsafe(fields, end) }, end + 1] as const;
                    },
                ),
            );
            return { exit, records };
        }, Effect.scoped);

        // --- [SSH]

        const ssh = yield* Effect.gen(function* () {
            const keys = path.join(home, 'keys');
            const [client, sshd, keygen] = yield* Effect.all([locate('ssh'), locate('sshd'), locate('ssh-keygen'), fs.makeDirectory(keys)], { concurrency: 'unbounded' });
            const PATH = [keys, environment.PATH].join(delimiter);
            yield* Effect.forEach(['host', 'user'], (name) => spawner.exitCode(ChildProcess.make(keygen, ['-q', '-t', 'ed25519', '-N', '', '-f', path.join(keys, name)])), { concurrency: 'unbounded', discard: true });
            yield* Effect.all(
                [
                    fs.writeFileString(path.join(keys, 'sshd_config'), `HostKey ${keys}/host\nAuthorizedKeysFile ${keys}/user.pub\nStrictModes no\nUsePAM no\nPermitRootLogin yes\nAcceptEnv RECORD\nForceCommand PATH=${environment.PATH} /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n`),
                    fs.writeFileString(path.join(keys, 'ssh_config'), `ProxyCommand ${sshd} -i -f ${keys}/sshd_config\nIdentityFile ${keys}/user\nIdentitiesOnly yes\nStrictHostKeyChecking no\nUserKnownHostsFile /dev/null\nLogLevel ERROR\nSendEnv RECORD\n`),
                    fs.writeFileString(path.join(keys, 'ssh'), `#!/bin/sh\nexec ${client} -F ${keys}/ssh_config "$@"\n`, { mode: 0o755 }),
                ],
                { concurrency: 'unbounded' },
            );
            return { PATH, ...(yield* startup(keys, 'zsh', '', PATH)) };
        }).pipe(Effect.cached);

        // --- [SHELLS]

        return {
            environment,
            ssh,
            workspace,
            locate,
            run,
            runShell: (program: string, source: string, variables?: Readonly<Record<string, string>>) => Effect.flatMap(locate(program), (binary) => run([binary, '-c', source], variables)),
            startup: (program: string, lines: string) => Effect.flatMap(fs.makeTempDirectoryScoped(), (folder) => startup(folder, program, lines, environment.PATH)),
            write: (name: string, body: string) => Effect.flatMap(fs.makeTempDirectoryScoped(), (folder) => write(folder, name, body)),
            covers,
            fits,
            findUnmatched: (recorded: Effect.Success<ReturnType<typeof run>>['records'], { candidates, invocations, files }: { readonly candidates: readonly Invocation[]; readonly invocations: readonly Invocation[]; readonly files: ReadonlyMap<string, string> }) => {
                const external = Map.groupBy(candidates, ({ program }) => (program._tag === 'External' ? program.name : undefined));
                const input = (call: Invocation) =>
                    Match.valueTags(call.stdin, {
                        Inherited: () => Option.some(''),
                        Closed: () => Option.some(''),
                        Text: ({ text }) => text,
                        File: ({ path: { text } }) => Option.flatMap(text, (file) => Option.fromUndefinedOr(files.get(file))),
                        Piped: () =>
                            Array.findFirst(invocations, (other) => other.program._tag === 'Builtin' && other.runs('echo') && other.feeds(call)).pipe(
                                Option.flatMap(Struct.get('argv')),
                                Option.map((argv) => `${argv.slice(1).join(' ')}\n`),
                            ),
                    });
                return recorded.flatMap((record) => {
                    const cwd = record.cwd.replace(/^\/private(?=\/(?:tmp|var)\b)/v, '');
                    const matched = external.get(record.program)?.some((call) => {
                        const { host, words } = call;
                        const directoryMatches = host._tag === 'Remote' || covers(host.cwd, record.cwd) || covers(host.cwd, cwd);
                        const literals = words.every(({ node, text }) => !Option.exists(node, ({ parts: [part, ...others] }) => part?.type === 'Lit' && others.length === 0 && /^[\w\-.\/]+$/v.test(part.value) && !Option.contains(text, part.value)));
                        return directoryMatches && literals && fits(words.slice(1), record.args) && !Option.exists(input(call), (value) => value !== record.input);
                    });
                    return matched === true ? [] : [[record.cwd, record.program, ...record.args, record.input]];
                });
            },
        };
    }),
}) {
    static readonly charsets = { ascii: { LC_ALL: 'C' }, utf8: { LC_ALL: 'C.UTF-8' } } as const;

    static readonly prepareEnvironment = Effect.gen(function* () {
        const { fs, path, locate, startup } = yield* shellFiles;
        const [folder, bin, bash] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped(), locate('bash')]);
        const [zsh, bashEnvironment] = yield* Effect.all(
            [
                startup(folder, 'zsh', '', bin),
                startup(folder, 'bash', '', bin),
                ...['cat', 'find'].map((name) => Effect.flatMap(locate(name), (file) => fs.symlink(file, path.join(bin, name)))),
                fs.writeFileString(path.join(bin, 'rec'), `#!${bash} -p\nIFS= read -rd '' input\nprintf '%s\\0' "$#" "$PWD" "\${0##*/}" "$@" "$input" >> "$RECORD"\n`, { mode: 0o755 }),
            ],
            { concurrency: 'unbounded' },
        );
        return { environment: { PATH: bin, ...zsh, ...bashEnvironment }, locate };
    });

    static readonly layer = (environment: Parameters<typeof InstalledShell.make>[0]) => Layer.effect(this, this.make(environment));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCount = Schema.decodeSync(Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Natural)));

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

// --- [FIXTURES] ------------------------------------------------------------------------

const shellFiles = Effect.gen(function* () {
    const [fs, path, searched] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.String('PATH')]);
    const directories = searched.split(delimiter);
    const locate = (program: string) =>
        Effect.findFirst(path.isAbsolute(program) ? [program] : directories.map((directory) => path.join(directory, program)), (candidate) => fs.exists(candidate)).pipe(
            Effect.flatMap(Effect.fromOption),
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${program} was not found on PATH`)),
        );
    const write = (folder: string, name: string, body: string) => {
        const file = path.join(folder, name);
        return Effect.as(fs.writeFileString(file, body), file);
    };
    const startup = Effect.fnUntraced(function* (folder: string, program: string, lines: string, bin: string) {
        const zsh = program.endsWith('zsh');
        const file = yield* write(folder, zsh ? '.zshenv' : 'startup', zsh ? `${lines}\nPATH=${Result.getOrThrow(CommandLine.quote(bin))}\n` : lines);
        return zsh ? { ZDOTDIR: folder } : { BASH_ENV: file };
    });
    return { fs, path, locate, write, startup };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstalledShell };
