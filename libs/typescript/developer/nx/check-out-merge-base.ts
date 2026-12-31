import { basename, delimiter, dirname, join, relative, sep } from 'node:path';
import process from 'node:process';
import { detectPackageManager, type ExecutorContext, getPackageManagerCommand } from '@nx/devkit';
import { createTaskId } from '@nx/devkit/internal';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Record, Result, Schema, String, Struct } from 'effect';
import { UserDirectories } from 'effect/persistence';
import { cacheDirectoryForWorkspace, resolveSharedDataLocation } from 'nx/src/utils/cache-directory';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { NxRuntime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

const Target = Schema.Struct({ ...Struct.Record(['project', 'target'], Schema.String), configuration: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePlan = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ tasks: Schema.Struct({ dependencies: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ id: Schema.String }))), tasks: Schema.Record(Schema.String, Schema.Struct({ target: Target })) }) })));

const isWithin = (base: string, path: string) => path === base || path.startsWith(`${base}${sep}`);

const environmentIn = ({ root, tree }: { readonly root: string; readonly tree: string }) =>
    Record.filterMap(process.env, (value = '') => {
        const mapped = value
            .split(delimiter)
            .map((path) => (isWithin(root, path) && !isWithin(tree, path) ? join(tree, relative(root, path)) : path))
            .join(delimiter);
        return mapped === value ? Result.failVoid : Result.succeed(mapped);
    });

const checkOutMergeBase = Object.assign(
    Effect.fnUntraced(function* (
        { root, nxJsonConfiguration, projectName = '', targetName = '', configurationName }: Pick<ExecutorContext, 'root' | 'nxJsonConfiguration'> & Partial<Record<'projectName' | 'targetName' | 'configurationName', string | undefined>>,
        { base = getBaseRef(nxJsonConfiguration) }: { readonly base?: string | undefined } = {},
    ) {
        const location = resolveSharedDataLocation(root);
        const tree = location.share === 'user' ? join(yield* UserDirectories.make().cache('merge-base'), location.dirName) : join(dirname(cacheDirectoryForWorkspace(root)), 'merge-base');
        const environment = environmentIn({ root, tree });
        const inside = { cwd: tree, env: { ...environment, NX_CACHE_DIRECTORY: undefined, NX_WORKSPACE_DATA_DIRECTORY: undefined, NX_PROJECT_GRAPH_CACHE_DIRECTORY: undefined, NAVGAN_HAND_BACK: undefined, CALLER_PLATFORM: undefined } };
        yield* NxRuntime.lock(`${tree}.lock`);
        const sha = yield* Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const commit = (yield* runProcess(['git', 'merge-base', '--', 'HEAD', base], { cwd: root })).stdout.trim();
            const git = (...args: readonly string[]) => runProcess(['git', '--git-dir=.git', '--work-tree=.', ...args], { cwd: tree });
            const reset = git('checkout', '--quiet', '--force', '--detach', commit).pipe(Effect.andThen(git('clean', '--quiet', '-ffd')));
            const recreate = fs.remove(tree, { recursive: true, force: true }).pipe(Effect.andThen(runProcess(['git', 'worktree', 'prune'], { cwd: root })), Effect.andThen(runProcess(['git', 'worktree', 'add', '--quiet', '--force', '--detach', tree, commit], { cwd: root })));
            const repair = runProcess(['git', 'worktree', 'repair'], { cwd: root }).pipe(
                Effect.andThen(reset),
                Effect.catch(() => recreate),
            );
            yield* (yield* fs.exists(tree)) ? reset.pipe(Effect.catch(() => repair)) : recreate;
            const { exec, ciInstall } = getPackageManagerCommand(detectPackageManager(tree), tree);
            yield* runProcess(String.split(ciInstall, ' '), inside);
            const { stdout: ignored } = yield* runProcess(['git', 'ls-files', '--others', '--ignored', '--exclude-standard', '-z', '--', ':(glob)*'], { cwd: root });
            yield* Effect.forEach(
                ignored.split('\0').filter((file) => file.length > 0 && basename(file) === file),
                (file) => Effect.andThen(fs.remove(join(tree, file), { force: true }), fs.symlink(join(root, file), join(tree, file))),
                { concurrency: 'unbounded', discard: true },
            );
            const id = createTaskId(projectName, targetName, configurationName);
            const invoke = [...String.split(exec, ' '), 'nx'] as const;
            const { tasks } = yield* Effect.flatMap(runProcess([...invoke, 'run', id, '--graph=stdout'], inside), ({ stdout }) => decodePlan(stdout));
            const required = (tasks.dependencies[id] ?? []).flatMap((each) => Array.fromNullishOr(tasks.tasks[each.id]?.target));
            yield* Effect.forEach(
                Record.values(Array.groupBy(required, ({ configuration, target }) => createTaskId('', target, configuration))),
                (group) => {
                    const [{ target, configuration }] = group;
                    const projects = Array.dedupe(group.map(Struct.get('project'))).toSorted();
                    return runProcess([...invoke, 'run-many', `--targets=${target}`, `--projects=${projects.join(',')}`, ...Array.fromNullishOr(configuration).map((name) => `--configuration=${name}`)], { ...inside, stdout: 'inherit', stderr: 'inherit' });
                },
                { discard: true },
            );
            return commit;
        }).pipe(NxRuntime.provide);
        return { base: { root: tree, environment, sha }, head: { root, environment: {} } };
    }),
    { environmentIn, options: { base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Ref whose merge base with HEAD the run measures against, defaulting to the nx.json base' }) } },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { checkOutMergeBase };
