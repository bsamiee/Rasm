import { matchesGlob, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Effect, Glob, identity, Order, type Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { MANIFEST, PYTEST, readWorkspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type Workspace = Effect.Success<ReturnType<typeof readWorkspace>>;
interface Checker {
    readonly target: string;
    readonly command: Array.NonEmptyReadonlyArray<string>;
    readonly cwd?: string;
    readonly paths?: readonly string[];
    readonly list?: (paths: readonly string[]) => readonly string[];
    readonly matches?: readonly string[];
    readonly ignore?: string;
    readonly sources?: readonly string[];
    readonly configs?: readonly string[];
    readonly variables?: readonly string[];
    readonly environment?: Readonly<Record<string, string>>;
    readonly resolves?: boolean;
    readonly locked?: boolean;
    readonly scoped?: boolean;
    readonly resolve?: () => ReturnType<Workspace['projects'][number]['environment']>;
    readonly cacheable?: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const PYTHON = ['*.py', '*.pyi'];
const BENCHMARKS = 'bench_*.py';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ environmentPath: Schema.optionalKey(Schema.String), benchmarkPath: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const option = (name: string, value: string | undefined): readonly string[] => (value === undefined ? [] : [name, value]);

const input = (folder: string, ...globs: readonly string[]) => posix.join('{workspaceRoot}', escapeGlob(folder), ...globs);

const contains = (folder: string, file: string) => isContainedRelativePath(posix.relative(folder, file));

const outermostRoots = (roots: readonly string[]) => {
    const distinct = new Set(roots);
    return [...distinct].filter((at) => ancestorDirectories(at).every((ancestor) => ancestor === at || !distinct.has(ancestor)));
};

const inferTargets = (workspace: Workspace, member: Workspace['projects'][number], outputPath: string | undefined, { environmentPath, benchmarkPath }: typeof Options.Type) => {
    const { name, root, base, owner, packaged, distribution, project: { scripts = {}, classifiers = [], dynamic = [], 'requires-python': range = '' } = {} } = member;
    const version = { runtime: 'uv self version --short' };
    const folder = outputPath ?? posix.join(workspace.root, 'dist');
    const exclusions = ancestorDirectories(folder).includes(root) ? [`!${input(folder, '**', '*')}`] : [];
    const files = [posix.join('{projectRoot}', '**', '*'), ...exclusions];
    const settings = ['.python-version', '.python-versions', 'uv.toml'].map((file) => input(workspace.root, file));
    const resolution = [...settings, input(workspace.lock)];
    const locking = [...workspace.manifests.map((file) => input(file)), ...resolution];
    const bounds = [...range.matchAll(CLAUSES)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['version']));
    const nearest = bounds.flatMap((bound) => [bound, ...Array.fromNullishOr(inc(bound, 'patch')), ...Array.fromNullishOr(inc(bound, 'minor'))]);
    const python = Array.fromNullishOr(minSatisfying(nearest, range)).flatMap((lowest) => ['--python-version', `${major(lowest)}.${minor(lowest)}`]);
    const cache = (tool: string) => UndefinedOr.map(environmentPath, (at) => posix.relative(base, posix.join(at, `.${tool}_cache`)));
    const configuration = (tool: string) => UndefinedOr.map(member.configuration(tool), (file) => posix.relative(base, file));
    const leaves = workspace.leaves.filter((leaf) => leaf === root);
    const pytest = {
        cwd: workspace.root,
        paths: member.blender ? [] : leaves,
        list: (paths: readonly string[]) => [...paths, ...(environmentPath === undefined ? [] : ['-o', `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', environmentPath, '.pytest_cache')}`])],
        sources: ['*'],
        configs: [...Record.keys(PYTEST), 'conftest.py'],
        variables: ['PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'],
        locked: true,
    };
    const checkers: readonly Checker[] = [
        {
            target: 'check--ty',
            command: Array.make('ty', 'check', '--error-on-warning', '--exclude-scripts'),
            cwd: workspace.root,
            paths: owner ? [workspace.root, ...outermostRoots(workspace.projects.map(Struct.get('root')).filter((at) => !contains(workspace.root, at)))] : [],
            configs: ['ty.toml', MANIFEST],
            sources: [...PYTHON, MANIFEST, '.ignore', '.gitignore'],
            variables: ['TY_UV', 'TY_CONFIG_FILE'],
            environment: { UV_LOCKED: 'true' },
            locked: true,
            scoped: true,
        },
        {
            target: 'check--mypy',
            command: Array.make('mypy'),
            list: (paths: readonly string[]) => [...paths, ...python, ...option('--cache-dir', cache('mypy'))],
        },
        {
            target: 'check--refurb',
            command: Array.make('refurb'),
            list: (paths: readonly string[]) => [...option('--config-file', configuration('refurb')), ...python, ...paths, ...(environmentPath === undefined ? [] : ['--']), ...option('--cache-dir', cache('refurb'))],
        },
        {
            target: 'check--vulture',
            command: Array.make('vulture'),
            list: (paths: readonly string[]) => [...option('--config', configuration('vulture')), ...paths],
            matches: ['*.py'],
            configs: [MANIFEST],
            variables: [],
            resolves: false,
        },
        {
            ...pytest,
            target: 'test--pytest',
            command: Array.make('pytest'),
            list: (paths: readonly string[]) => [
                ...pytest.list(paths),
                ...paths.flatMap((at) => {
                    const directory = at.replaceAll(/[[?*]/gu, '[$&]');
                    return [`--ignore-glob=${posix.join(directory, BENCHMARKS)}`, `--ignore-glob=${posix.join(directory, '*', BENCHMARKS)}`];
                }),
            ],
            matches: member.tests,
            ignore: BENCHMARKS,
            resolve: () => Result.orElse(member.environment('pytest', 'test'), () => member.environment('pytest')),
        },
        {
            ...pytest,
            target: 'bench--pytest',
            command: Array.make('pytest', '-p', 'benchmark', '-o', `python_files=${BENCHMARKS}`, ...(benchmarkPath === undefined ? [] : ['--benchmark-autosave', '--benchmark-storage', posix.relative(workspace.root, benchmarkPath)])),
            matches: [BENCHMARKS],
            resolve: () => member.environment('pytest-benchmark', 'bench'),
            cacheable: false,
        },
    ];
    const checks = Array.filterMap(
        checkers,
        ({
            target,
            command,
            cwd = base,
            paths = leaves,
            list = identity<readonly string[]>,
            matches = PYTHON,
            ignore,
            sources = matches,
            configs = ['mypy.ini', '.mypy.ini', MANIFEST, 'setup.cfg'],
            variables = ['MYPYPATH'],
            environment: extraEnv = {},
            resolves = true,
            locked = false,
            scoped = false,
            resolve = () => member.environment(Array.headNonEmpty(command)),
            cacheable = true,
        }) =>
            Result.map(paths.length > 0 ? resolve() : Result.failVoid, ({ group, selection, projects }) => {
                const environment = UndefinedOr.map(environmentPath, (at) => posix.join(at, group ?? '.venv'));
                const outside = contains(workspace.root, cwd) ? [] : ['--project', posix.relative(cwd, workspace.root)];
                const run = ['uv', 'run', locked ? '--locked' : '--frozen', '--no-active', environment === undefined ? '--isolated' : '--exact', ...outside, ...selection, '--all-extras', '--no-default-groups', ...option('--group', group)];
                const env = { ...extraEnv, ...(environment !== undefined && { UV_PROJECT_ENVIRONMENT: posix.relative(workspace.root, environment) }) };
                const row = {
                    executor: 'nx:run-commands',
                    cache: cacheable,
                    options: { command: [...run, ...command, ...list(paths.map((at) => posix.relative(cwd, at) || '.'))], cwd, ...(Object.keys(env).length > 0 && { env }) },
                    inputs: [
                        ...Array.cartesianWith(paths, sources, (at, glob) => input(at, '**', glob)),
                        ...exclusions,
                        ...Array.cartesianWith(Array.dedupe([cwd, ...paths].flatMap((at) => ancestorDirectories(posix.join(at, '*')))), configs, (at, file) => input(at, file)),
                        ...variables.map((variable) => ({ env: variable })),
                        { runtime: `uv --color never python find --show-version --directory ${quoteShellArg(workspace.root)}` },
                        ...(locked ? locking : resolution),
                        ...(resolves ? ['platform', '^default', { input: 'default', projects }, { input: 'default', projects, dependencies: true }] : []),
                    ],
                    metadata: { help: { command: `uv run ${command.join(' ')} --help`, example: {} } },
                } satisfies TargetConfiguration;
                return { target, row, scoped, ignore, patterns: Array.cartesianWith(paths, matches, (at, file) => posix.join(escapeGlob(at), '**', file)) };
            }),
    );
    const targets: Record<string, TargetConfiguration> = {
        ...(owner && {
            'check--uv': {
                command: 'uv lock --check',
                options: { cwd: root },
                cache: true,
                inputs: [...locking, version, { env: 'UV_PREVIEW_FEATURES' }],
                metadata: { help: { command: 'uv lock --help', example: { args: ['--offline'] } } },
            },
            'upgrade--uv': {
                options: { cwd: root, commands: [{ apply: ['uv', 'lock', '--upgrade'], preview: ['uv', 'lock', '--upgrade', '--dry-run'] }] },
                inputs: locking,
                metadata: { help: { command: 'uv lock --help', example: { options: { dryRun: true } } } },
            },
        }),
        ...(packaged && {
            'build--uv': {
                executor: 'nx:run-commands',
                cache: true,
                options: { command: ['uv', 'build', '--package', name, '--no-sources', ...(outputPath === undefined ? [] : ['--out-dir', posix.relative(workspace.root, outputPath), '--clear', '--no-create-gitignore'])], cwd: workspace.root },
                inputs: [...files, input(workspace.root, MANIFEST), ...settings, version],
                outputs: outputPath === undefined ? [`${distribution}.tar.gz`, `${distribution}-*.whl`, '.gitignore'].map((file) => input(folder, file)) : [posix.join('{workspaceRoot}', outputPath)],
                metadata: { help: { command: 'uv build --help', example: { args: ['--wheel'] } } },
            },
            'attach--gh': { dependsOn: ['build--uv'] },
        }),
        ...(packaged &&
            !Record.isEmptyRecord(scripts) && {
                'install--uv': {
                    command: [
                        'uv --color never export --locked --package',
                        name,
                        '--no-default-groups --no-emit-local --no-hashes --quiet | uv tool install --constraints -',
                        ...member.locals.map((local) => `--reinstall-package ${local}`),
                        ...option('--python', range === '' ? undefined : quoteShellArg(range)),
                        '.',
                    ].join(' '),
                    options: { cwd: root },
                    inputs: [...files, ...resolution],
                    metadata: { description: 'Installs the member scripts at the versions uv.lock pins', help: { command: 'uv tool install --help', example: { args: ['--editable'] } } },
                },
            }),
        ...(packaged &&
            !(dynamic.includes('classifiers') || classifiers.some((classifier) => classifier.startsWith('Private ::'))) && {
                'nx-release-publish': {
                    options: { publish: ['uv', 'publish', ...option('--index', workspace.index)], preview: ['--dry-run'], credential: 'ACTIONS_ID_TOKEN_REQUEST_URL' },
                    dependsOn: ['build--uv'],
                    metadata: { help: { command: 'uv publish --help', example: { options: { dryRun: true } } } },
                },
            }),
    };
    return { checks, targets, patterns: [...leaves.map((leaf) => posix.join(Glob.escape(leaf), '**', '__pycache__')), ...(owner ? [Glob.escape(posix.join(root, '.venv'))] : [])] };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/uv.lock', function* (locks, workspace) {
    const { workspaceRoot, options } = workspace;
    const directories = yield* Schema.decodeUnknownEffect(Options)(options);
    const { environmentPath } = directories;
    const installed = Array.fromNullishOr(yield* Effect.promise(() => which('uv', { nothrow: true })));
    const read = (lock: string) =>
        Effect.map(readWorkspace(workspaceRoot, lock), (uv) => ({
            ...Struct.pick(uv, ['sources', 'warnings']),
            installed,
            members: uv.projects.map((member) => ({ lock, ...Struct.pick(member, ['name', 'root', 'dependencies']), ...inferTargets(uv, member, options.outputPath, directories) })),
        }));
    const workspaces = yield* workspace.forEach(locks, (lock) => workspace.memoize(lock, read(lock), () => Effect.succeed(installed)));
    const members = workspaces.flatMap(([, uv]) => uv.members);
    const roots = new Set(members.map(Struct.get('root')));
    const generated = Array.cartesianWith(members.map(Struct.get('name')), [environmentPath, options.outputPath].flatMap(Array.fromNullishOr), (name, at) => at.replaceAll('{projectName}', name));
    const globs = Array.dedupe(members.flatMap(({ checks }) => checks.flatMap(Struct.get('patterns'))));
    const files = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspaceRoot, globs));
    const matched = new Map(globs.map((glob, index) => [glob, files[index] ?? []] as const));
    const applies =
        (belongs: Predicate.Predicate<string>) =>
        ({ ignore, patterns, scoped }: (typeof members)[number]['checks'][number]) =>
            patterns.some((glob) => (matched.get(glob) ?? []).some((file) => (ignore === undefined || !matchesGlob(posix.basename(file), ignore)) && (!scoped || belongs(file))));
    const [shallowest = ''] = Array.sortWith(locks, (lock) => ancestorDirectories(lock).length, Order.Number);
    return members.map(({ lock, name, root, dependencies, checks, patterns, targets }) => {
        const foreign = members.filter((member) => member.lock !== lock).map(Struct.get('root'));
        const excluded = outermostRoots([...foreign, ...generated].filter((at) => at !== root && contains(root, at)));
        const belongs = (file: string) => excluded.every((at) => !contains(at, file));
        const applicable = checks.filter(applies(belongs));
        const excludedArguments = excluded.flatMap((at) => ['--exclude', `./${Glob.escape(posix.relative(root, at)).replaceAll(' ', String.raw`\ `)}/`]);
        const excludedInputs = excluded.map((at) => `!${input(at, '**', '*')}`);
        const folders = Array.cartesianWith(Array.take(applicable, 1), Array.fromNullishOr(environmentPath), (_, at) => ({ variable: 'NX_WORKSPACE_ROOT', segments: at.split('/') }));
        const commands = root === posix.dirname(shallowest) ? [['uv', 'cache', 'prune']] : [];
        return [
            lock,
            {
                projects: {
                    [root]: {
                        name,
                        metadata: { technologies: ['python'] },
                        ...('build--uv' in targets && { release: { version: { versionActionsOptions: { lock } } } }),
                        implicitDependencies: dependencies.filter((at) => roots.has(at)).map((at) => `directory:${escapeGlob(at)}`),
                        targets: {
                            ...targets,
                            ...Record.fromIterableWith(applicable, ({ target, row, scoped }) => [
                                target,
                                scoped
                                    ? {
                                          ...row,
                                          options: { ...row.options, command: [...row.options.command, ...excludedArguments] },
                                          inputs: [...row.inputs, ...excludedInputs],
                                      }
                                    : row,
                            ]),
                            ...(folders.length + commands.length + patterns.length > 0 && {
                                'clean--uv': {
                                    options: { commands, cwd: root },
                                    configurations: { cache: { folders, patterns } },
                                },
                            }),
                        },
                    },
                },
            },
        ];
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
