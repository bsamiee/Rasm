import { basename, dirname, join, posix } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { ExitError } from '@rasm/process/errors';
import type { SshClient } from '@rasm/ssh/client';
import type { Destination } from '@rasm/ssh/destination';
import { Array, Cause, Effect, FileSystem, Option, Record, Schema, Stream, String } from 'effect';
import { CommandLine } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLayout = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString, Schema.NonEmptyString, Schema.NonEmptyString, Schema.NonEmptyString]));
const encoder = new TextEncoder();
const input = (text: string) => ({ stdin: Stream.make(encoder.encode(text)) });
const records = (text: string) => text.split('\0').filter(String.isNonEmpty);

const outermost = (paths: readonly string[]) => {
    const held = new Set(paths);
    return held
        .values()
        .filter((at) => !NxWorkspace.ancestors(at).some((parent) => held.has(parent)))
        .toArray();
};

const settle = Effect.fnUntraced(function* <E, F>(subject: string, { stderr, exit }: { readonly stderr: Stream.Stream<Uint8Array, E>; readonly exit: Effect.Effect<ExitError['reason'], F> }) {
    const [errors, reason] = yield* Effect.all([stderr.pipe(Stream.decodeText, Stream.mkString), exit], { concurrency: 'unbounded' });
    yield* reason._tag === 'Exited' && reason.code === 0 ? Effect.void : ExitError.of({ subject, reason, stdout: '', stderr: errors });
});

const capture = Effect.fnUntraced(function* (root: string, against: string) {
    const fs = yield* FileSystem.FileSystem;
    const repository = join(yield* fs.makeTempDirectoryScoped(), 'source');
    const [common, index, objects, format, head] = yield* run(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir', '--git-path', 'index', '--git-path', 'objects', '--show-object-format', 'HEAD'], { cwd: root }).pipe(
        Effect.flatMap(({ stdout }) => decodeLayout(Array.fromIterable(String.linesIterator(stdout)))),
    );
    yield* run(['git', 'init', '--quiet', '--bare', '--template=', `--object-format=${format}`, '--', repository]);
    yield* fs.makeDirectory(join(repository, 'objects', 'info'), { recursive: true });
    yield* fs.writeFileString(join(repository, 'objects', 'info', 'alternates'), `${objects}\n`);
    yield* fs.copy(index, join(repository, 'index'), { preserveTimestamps: true });
    const git = (args: readonly string[], options?: ReturnType<typeof input>) => run(['git', ...args], { cwd: root, env: { GIT_INDEX_FILE: join(repository, 'index'), GIT_OBJECT_DIRECTORY: join(repository, 'objects') }, ...options }).pipe(Effect.map(({ stdout }) => stdout.trimEnd()));

    const url = yield* git(['config', '--default', '', '--get', 'remote.origin.url']);
    const base = yield* git(['merge-base', '--', head, against]);
    const staged = yield* git(['write-tree']);
    const intended = yield* git(['diff-files', '--name-only', '--diff-filter=A', '-z']).pipe(Effect.flatMap((names) => git(['hash-object', '-w', '--stdin'], input(names))));
    yield* git(['add', '--all']);
    const working = yield* git(['write-tree']);
    const repositories = records(yield* git(['ls-tree', '-r', '-z', working])).filter(String.startsWith('160000 '));
    yield* Array.match(repositories, { onEmpty: () => Effect.void, onNonEmpty: (entries) => Effect.fail(new Cause.IllegalArgumentError(`A capture cannot carry nested repositories: ${entries.join(', ')}`)) });

    const revision = { base, head, staged, working };
    const boundary = yield* git(['rev-list', '--boundary', head, '--not', base]);
    const shallow = new Set([base, ...Array.fromIterable(String.linesIterator(boundary)).flatMap((line) => (line.startsWith('-') ? [line.slice(1)] : []))]);
    yield* fs.writeFileString(join(repository, 'shallow'), `${[...shallow].join('\n')}\n`);
    yield* run(
        ['git', '-C', repository, 'update-ref', '--stdin'],
        input(
            Record.toEntries({ ...revision, intended })
                .map(([name, id]) => `create refs/source/${name} ${id}\n`)
                .join(''),
        ),
    );

    const edits = Effect.map(git(['ls-files', '-z', '--modified', '--deleted', '--others', '--exclude-standard']), (names) => Array.fromIterable(new Set(records(names))));

    const place = Effect.fnUntraced(function* (ssh: SshClient['Service'], host: Destination, { pool, keep = [], enter = [] }: { readonly pool: string; readonly keep?: readonly string[]; readonly enter?: readonly string[] }) {
        const claim = Array.make(
            'sh',
            '-c',
            `set -eu
number=0
while :; do
    slot=$1/$number
    mkdir -p -- "$slot"
    exec 9>"$slot/lease"
    flock -n 9 && flock -n "$slot" true && break
    [ $? -eq 1 ]
    number=$((number + 1))
done
echo "$number"
exec cat >/dev/null`,
            'sh',
            pool,
        );
        const held = yield* ssh.exec(host, claim, { stdin: 'pipe' });
        const number = yield* held.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead, Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => Effect.andThen(settle(`${host.name}:${pool}`, held), new Cause.NoSuchElementError(`No checkout in ${pool}`)) })));
        const slot = posix.join(pool, number);
        const tree = posix.join(slot, basename(dirname(common)));
        const command = (words: Array.NonEmptyReadonlyArray<CommandLine.Word>) => Array.make<Array.NonEmptyArray<CommandLine.Word>>('sh', '-c', 'exec 9<"$1" && flock -s 9 && cd -- "$2" && shift 2 && exec "$@"', 'sh', slot, tree, ...enter, ...words);

        yield* Effect.gen(function* () {
            const words = Array.make(
                'sh',
                '-c',
                `set -eu
exec 9<"$1" 3<&0 4>&1 </dev/null >&2
flock -s 9
tree=$2 format=$3 url=$4
shift 4
git init --quiet --template= --object-format="$format" -- "$tree"
cd -- "$tree"
find .git -name '*.lock' -type f -exec rm -f -- {} +
[ -z "$url" ] || git config remote.origin.url "$url"
git fetch --quiet --no-tags --no-write-fetch-head --update-shallow --depth=2147483647 fd::3,4 '+refs/source/*:refs/source/*'
exec 3<&- 4>&-
GIT_INDEX_FILE=.git/materialized git read-tree --reset -u refs/source/working
GIT_INDEX_FILE=.git/materialized git clean --quiet -ffdx "$@"
git update-ref --no-deref HEAD refs/source/head
git read-tree --reset refs/source/staged
git cat-file blob refs/source/intended | GIT_LITERAL_PATHSPECS=1 git add --intent-to-add --force --pathspec-from-file=- --pathspec-file-nul
git status --porcelain >/dev/null`,
                'sh',
                slot,
                tree,
                format,
                url,
                ...keep.flatMap((pattern) => ['-e', pattern]),
            );
            const server = yield* spawn(['git', 'upload-pack', repository], { stderr: 'inherit' });
            const session = yield* ssh.exec(host, words, { stdin: server.stdout });
            yield* Effect.all([Stream.run(session.stdout, server.stdin).pipe(Effect.ignore), settle(`${host.name}:${tree}`, session)], { concurrency: 'unbounded', discard: true });
        }).pipe(Effect.scoped);

        const shell = yield* ssh.command(host).pipe(Effect.flatMap((words) => Effect.fromResult(CommandLine.join(words))));
        const program = yield* Effect.fromResult(CommandLine.join(command(['rsync'])));
        const remote = `${host.name}:${tree}/`;
        const copy = (paths: readonly string[], from: string, to: string, ...flags: readonly string[]) => (paths.length === 0 ? Effect.void : Effect.asVoid(run(['rsync', '-rlptHcz', '--from0', '--files-from=-', ...flags, '-e', shell, `--rsync-path=${program}`, from, to], input(paths.join('\0')))));

        return {
            tree,
            command,
            send: (paths: readonly string[]) => copy(outermost(paths), `${root}/`, remote),
            collect: Effect.fnUntraced(function* (paths: readonly string[]) {
                const directory = NxWorkspace.dataDirectory(root);
                yield* fs.makeDirectory(directory, { recursive: true });
                const staging = yield* fs.makeTempDirectoryScoped({ directory, prefix: 'products-' });
                const members = outermost(paths);
                yield* copy(members, remote, staging, `--copy-dest=${root}`);
                return members.map((at) => [join(staging, at), join(root, at)] as const);
            }),
        };
    });
    return { revision, edits, place };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { capture };
