import { basename, dirname, join, relative, resolve } from 'node:path';
import { stripVTControlCharacters } from 'node:util';
import { Clangd } from '@rasm/nx-cpp/clangd';
import { ContentStore } from '@rasm/nx-cpp/content-store';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Clock, Console, Effect, FileSystem, Function, Record, Ref, Schedule, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PLACE = /^[\t ]*(?<path>[^\s\(:]+\.\w+)[\(:](?<line>\d+)(?:[,:]\d+)?\)?:? (?<text>(?:fatal )?(?:error|hint|notice|warning)[^\n]*)/v;
const TITLED = /^(?<level>error|warning)\[(?<code>[\w\-]+)\]: (?<message>[^\n]*)\n\s*--> (?<at>[^\n]+:\d+:\d+)/gmv;
const CODED = /^(?<at>[^\s:]+\.py:\d+:\d+):? (?=\[?[A-Z]+\d)/gmv;
const STOPPED = /stops (?<count>\d+ shaders)\n$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Owners = Schema.fromJsonString(Schema.Record(Schema.String, Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const Rounds = Effect.fnUntraced(function* <E, R>(root: string, { owners: table, also = 'true' }: { readonly owners: string; readonly also?: string }, check: (tree: string, shaders: readonly string[]) => Effect.Effect<{ readonly findings: readonly string[]; readonly summary: string }, E, R>) {
    const fs = yield* FileSystem.FileSystem;
    const scratch = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), (at) => fs.realPath(at));
    const tree = join(scratch, basename(root));
    const git = (at: string, ...words: readonly string[]) => Effect.map(runProcess(['git', '-C', at, ...words], { env: { GIT_INDEX_FILE: join(scratch, 'index') }, extendEnv: true }), ({ stdout }) => stdout.trim());
    const checkout = (...words: readonly string[]) => runProcess(['git', '-C', root, 'worktree', ...words]);
    yield* Effect.acquireRelease(checkout('add', '--detach', '--quiet', tree, 'HEAD'), () => Effect.ignore(checkout('remove', '--force', tree)));
    yield* fs.copyFile(resolve(root, yield* Effect.map(runProcess(['git', 'rev-parse', '--git-path', 'index'], { cwd: root }), ({ stdout }) => stdout.trim())), join(scratch, 'index'));
    const last = yield* Ref.make('');

    const round = Effect.fnUntraced(function* (state: string) {
        const started = yield* Clock.currentTimeMillis;
        const owners = Record.map(yield* NxWorkspace.decodeFile(Owners, table), (pattern) => new RegExp(pattern, 'v'));
        const commit = yield* git(root, 'commit-tree', state, '-p', 'HEAD', '-m', 'snapshot');
        yield* runProcess(['git', '-C', tree, 'checkout', '--quiet', '--detach', '--force', commit]);
        const { files, diagnose } = yield* Clangd(tree, root);
        const { stdout } = yield* runProcess(['git', '-C', tree, 'ls-files', '--', '*.metal']);
        const [compiled, read] = yield* Effect.all([check(tree, stdout.split('\n').filter(String.isNonEmpty)), Effect.forEach(files, diagnose, { concurrency: ContentStore.places })], { concurrency: 'unbounded' });
        const told = yield* runProcess(['bash', '-c', also], { cwd: root, accepts: Function.constTrue });
        const printed = stripVTControlCharacters(`${told.stdout}\n${told.stderr}`)
            .replaceAll(TITLED, '$<at>: $<level>: $<message> [$<code>]')
            .replaceAll(CODED, '$<at>: error: ')
            .split(/(?<=\n)/v);
        const rows = [...printed, ...compiled.findings, ...read.flatMap(({ text }) => text.split(/(?<=\n)/v))].flatMap((finding) =>
            Array.fromNullishOr(PLACE.exec(finding)?.groups)
                .map(({ path = '', line = '', text = '' }) => ({ path: relative(root, resolve(root, path)), line, text }))
                .map(({ path, line, text }) => ({ owner: Record.keys(owners).find((owner) => owners[owner]?.test(path) === true) ?? 'lead', row: `- \`${path}:${line}\` ${text}${STOPPED.exec(finding)?.groups?.['count']?.replace(/^/v, ', stops ') ?? ''}` })),
        );
        const found = Record.map(Array.groupBy(rows, Struct.get('owner')), (held) => `${Array.dedupe(held.map(Struct.get('row'))).join('\n')}\n`);
        const folder = join(dirname(table), 'found');
        yield* fs.makeDirectory(folder, { recursive: true });
        yield* Effect.forEach(Record.toEntries(found), ([owner, text]) => fs.writeFileString(join(folder, `${owner}.md`), text), { discard: true });
        yield* Effect.forEach(
            Array.difference(
                yield* fs.readDirectory(folder),
                Record.keys(found).map((owner) => `${owner}.md`),
            ),
            (name) => fs.remove(join(folder, name)),
            { discard: true },
        );
        const seconds = Math.round(((yield* Clock.currentTimeMillis) - started) / 1000);
        yield* Console.log(`${commit.slice(0, 10)} in ${seconds} s: ${compiled.summary}, ${read.filter(({ text }) => text === '').length} of ${read.length} files clean in clangd, ${rows.length} findings in ${relative(root, folder)}`);
    }, Effect.scoped);

    yield* Effect.gen(function* () {
        yield* git(root, 'add', '--all');
        const state = yield* git(root, 'write-tree');
        const before = yield* Ref.getAndSet(last, state);
        yield* before === state ? Effect.void : round(state);
    }).pipe(Effect.repeat(Schedule.spaced('5 seconds')));
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rounds };
