import { homedir } from 'node:os';
import { basename, delimiter, dirname, join, relative, sep } from 'node:path';
import process from 'node:process';
import { detectPackageManager, type ExecutorContext, getPackageManagerCommand } from '@nx/devkit';
import { createTaskId } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Record, Result, Schema, String, Struct } from 'effect';
import { cacheDirectoryForWorkspace, resolveSharedDataLocation } from 'nx/src/utils/cache-directory';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { Runtime } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Target = Schema.Struct({ ...Struct.Record(['project', 'target'], Schema.String), configuration: Schema.optionalKey(Schema.String) });
const decodePlan = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ tasks: Schema.Struct({ dependencies: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ id: Schema.String }))), tasks: Schema.Record(Schema.String, Schema.Struct({ target: Target })) }) })));
const under = (base: string, at: string) => at === base || at.startsWith(`${base}${sep}`);

const checkouts = Object.assign(
    Effect.fnUntraced(function* (
        { root, nxJsonConfiguration, projectName = '', targetName = '', configurationName }: Pick<ExecutorContext, 'root' | 'nxJsonConfiguration'> & Partial<Record<'projectName' | 'targetName' | 'configurationName', string | undefined>>,
        { base = getBaseRef(nxJsonConfiguration) }: { readonly base?: string | undefined } = {},
    ) {
        const location = resolveSharedDataLocation(root);
        const cacheHome = Option.getOrElse(Option.liftPredicate(process.env['XDG_CACHE_HOME'] ?? '', String.isNonEmpty), () => join(homedir(), '.cache'));
        const tree = location.share === 'user' ? join(cacheHome, 'merge-base', location.dirName) : join(dirname(cacheDirectoryForWorkspace(root)), 'merge-base');
        const environment = Record.filterMap(process.env, (value = '') => {
            const mapped = value
                .split(delimiter)
                .map((path) => (under(root, path) && !under(tree, path) ? join(tree, relative(root, path)) : path))
                .join(delimiter);
            return mapped === value ? Result.failVoid : Result.succeed(mapped);
        });
        const inside = { cwd: tree, env: { ...environment, NX_CACHE_DIRECTORY: undefined, NX_WORKSPACE_DATA_DIRECTORY: undefined, NX_PROJECT_GRAPH_CACHE_DIRECTORY: undefined } };
        yield* Runtime.hold(`${tree}.lock`);
        const sha = yield* Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const commit = (yield* run(['git', 'merge-base', '--', 'HEAD', base], { cwd: root })).stdout.trim();
            const git = (...args: readonly string[]) => run(['git', '--git-dir=.git', '--work-tree=.', ...args], { cwd: tree });
            const reset = git('checkout', '--quiet', '--force', '--detach', commit).pipe(Effect.andThen(git('clean', '--quiet', '-ffd')));
            const recreate = fs.remove(tree, { recursive: true, force: true }).pipe(Effect.andThen(run(['git', 'worktree', 'prune'], { cwd: root })), Effect.andThen(run(['git', 'worktree', 'add', '--quiet', '--force', '--detach', tree, commit], { cwd: root })));
            const repair = run(['git', 'worktree', 'repair'], { cwd: root }).pipe(
                Effect.andThen(reset),
                Effect.catch(() => recreate),
            );
            yield* (yield* fs.exists(tree)) ? reset.pipe(Effect.catch(() => repair)) : recreate;
            const { exec, ciInstall } = getPackageManagerCommand(detectPackageManager(tree), tree);
            yield* run(String.split(ciInstall, ' '), inside);
            const { stdout: ignored } = yield* run(['git', 'ls-files', '--others', '--ignored', '--exclude-standard', '-z', '--', ':(glob)*'], { cwd: root });
            yield* Effect.forEach(
                ignored.split('\0').filter((file) => file.length > 0 && basename(file) === file),
                (file) => Effect.andThen(fs.remove(join(tree, file), { force: true }), fs.symlink(join(root, file), join(tree, file))),
                { concurrency: 'unbounded', discard: true },
            );
            const id = createTaskId(projectName, targetName, configurationName);
            const invoke = [...String.split(exec, ' '), 'nx'] as const;
            const { tasks } = yield* Effect.flatMap(run([...invoke, 'run', id, '--graph=stdout'], inside), ({ stdout }) => decodePlan(stdout));
            const required = (tasks.dependencies[id] ?? []).flatMap((each) => Array.fromNullishOr(tasks.tasks[each.id]?.target));
            yield* Effect.forEach(
                Record.values(Array.groupBy(required, ({ configuration }) => configuration ?? '')),
                (group) => {
                    const flags = Record.collect({ targets: 'target', projects: 'project', configuration: 'configuration' } as const, (flag, field) => ({ flag, values: Array.dedupe(group.flatMap((each) => Array.fromNullishOr(each[field]))).toSorted() })).filter(({ values }) => values.length > 0);
                    return run([...invoke, 'run-many', ...flags.map(({ flag, values }) => `--${flag}=${values.join(',')}`)], { ...inside, stdout: 'inherit', stderr: 'inherit' });
                },
                { discard: true },
            );
            return commit;
        }).pipe(Runtime.provide);
        return { base: { root: tree, environment, sha }, head: { root, environment: {} } };
    }),
    { options: { base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Ref whose merge base with HEAD the run measures against, defaulting to the nx.json base' }) } },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { checkouts };
