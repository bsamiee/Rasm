import { posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Effect, Glob, identity, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { MANIFEST, PYTEST, readWorkspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type Workspace = Effect.Success<ReturnType<typeof readWorkspace>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ environmentPath: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const option = (name: string, value: string | undefined): readonly string[] => (value === undefined ? [] : [name, value]);

const input = (folder: string, ...globs: readonly string[]) => posix.join('{workspaceRoot}', escapeGlob(folder), ...globs);

const inferTargets = (workspace: Workspace, member: Workspace['projects'][number], outputPath: string | undefined, environmentPath: string | undefined) => {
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
    const checkers = [
        {
            target: 'check--ty',
            command: Array.make('ty', 'check'),
            cwd: workspace.root,
            paths: owner ? workspace.leaves : [],
            configs: ['ty.toml', MANIFEST],
            variables: ['TY_UV', 'TY_CONFIG_FILE'],
            description: 'Type-checks every member of the uv workspace in one ty check run',
        },
        {
            target: 'check--mypy',
            command: Array.make('mypy'),
            list: (paths: readonly string[]) => [...paths, ...python, ...option('--cache-dir', cache('mypy'))],
            description: 'Type-checks the member with mypy and the plugins its configuration loads',
        },
        {
            target: 'check--refurb',
            command: Array.make('refurb'),
            list: (paths: readonly string[]) => [...option('--config-file', configuration('refurb')), ...python, ...paths, ...(environmentPath === undefined ? [] : ['--']), ...option('--cache-dir', cache('refurb'))],
            description: 'Reports the findings of the member with refurb over a mypy build',
        },
        {
            target: 'check--vulture',
            command: Array.make('vulture'),
            list: (paths: readonly string[]) => [...option('--config', configuration('vulture')), ...paths],
            matches: ['*.py'],
            configs: [MANIFEST],
            variables: [],
            resolves: false,
            description: 'Reports the code of the member nothing reads with vulture, under the nearest [tool.vulture] table',
        },
        {
            target: 'test--pytest',
            command: Array.make('pytest'),
            cwd: workspace.root,
            list: (paths: readonly string[]) => [...paths, ...(environmentPath === undefined ? [] : ['-o', `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', environmentPath, '.pytest_cache')}`])],
            matches: member.tests,
            sources: ['*'],
            configs: [...Record.keys(PYTEST), 'conftest.py'],
            variables: ['PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'],
            description: 'Runs the member tests with pytest',
        },
    ];
    const checks = Array.filterMap(checkers, ({ target, command, cwd = base, paths = leaves, list = identity<readonly string[]>, matches = ['*.py', '*.pyi'], sources = matches, configs = ['mypy.ini', '.mypy.ini', MANIFEST, 'setup.cfg'], variables = ['MYPYPATH'], resolves = true, description }) =>
        Result.map(paths.length > 0 ? member.environment(Array.headNonEmpty(command)) : Result.failVoid, ({ group, selection, projects }) => {
            const environment = UndefinedOr.map(environmentPath, (at) => posix.join(at, group ?? '.venv'));
            const outside = isContainedRelativePath(posix.relative(workspace.root, cwd)) ? [] : ['--project', posix.relative(cwd, workspace.root)];
            const run = ['uv', 'run', '--frozen', '--no-active', environment === undefined ? '--isolated' : '--exact', ...outside, ...selection, '--all-extras', '--no-default-groups', ...option('--group', group)];
            const row: TargetConfiguration = {
                executor: 'nx:run-commands',
                cache: true,
                options: { command: [...run, ...command, ...list(paths.map((at) => posix.relative(cwd, at) || '.'))], cwd, ...(environment !== undefined && { env: { UV_PROJECT_ENVIRONMENT: posix.relative(workspace.root, environment) } }) },
                inputs: [
                    ...Array.cartesianWith(paths, sources, (at, glob) => input(at, '**', glob)),
                    ...exclusions,
                    ...Array.cartesianWith(Array.dedupe([cwd, ...paths].flatMap((at) => ancestorDirectories(posix.join(at, '*')))), configs, (at, file) => input(at, file)),
                    ...variables.map((env) => ({ env })),
                    { runtime: `uv --color never python find --show-version --directory ${quoteShellArg(workspace.root)}` },
                    ...resolution,
                    ...(resolves ? ['platform', '^default', { input: 'default', projects }, { input: 'default', projects, dependencies: true }] : []),
                ],
                metadata: { description, help: { command: `uv run ${command.join(' ')} --help`, example: {} } },
            };
            return { target, row, patterns: Array.cartesianWith(paths, matches, (at, file) => posix.join(escapeGlob(at), '**', file)) };
        }),
    );
    const targets: Record<string, TargetConfiguration> = {
        ...(owner && {
            'check--uv': {
                command: 'uv lock --check',
                options: { cwd: root },
                cache: true,
                inputs: [...locking, version, { env: 'UV_PREVIEW_FEATURES' }],
                metadata: { description: 'Checks that uv.lock holds every change the manifests state with uv lock --check, writing nothing', help: { command: 'uv lock --help', example: { args: ['--offline'] } } },
            },
            'upgrade--uv': {
                options: { cwd: root, commands: [{ apply: ['uv', 'lock', '--upgrade'], preview: ['uv', 'lock', '--upgrade', '--dry-run'] }] },
                inputs: locking,
                metadata: { description: 'Moves every locked package to its newest allowed release with uv lock --upgrade', help: { command: 'uv lock --help', example: { options: { dryRun: true } } } },
            },
        }),
        ...(packaged && {
            'build--uv': {
                executor: 'nx:run-commands',
                cache: true,
                options: { command: ['uv', 'build', '--package', name, '--no-sources', ...(outputPath === undefined ? [] : ['--out-dir', posix.relative(workspace.root, outputPath), '--clear', '--no-create-gitignore'])], cwd: workspace.root },
                inputs: [...files, input(workspace.root, MANIFEST), ...settings, version],
                outputs: outputPath === undefined ? [`${distribution}.tar.gz`, `${distribution}-*.whl`, '.gitignore'].map((file) => input(folder, file)) : [posix.join('{workspaceRoot}', outputPath)],
                metadata: { description: 'Builds the member sdist and wheel with uv build', help: { command: 'uv build --help', example: { args: ['--wheel'] } } },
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
                    metadata: {
                        description: "Installs the member scripts from the checkout into uv's tool folder at the versions uv.lock pins, on an interpreter its requires-python accepts, with uv export piped to uv tool install --constraints",
                        help: { command: 'uv tool install --help', example: { args: ['--editable'] } },
                    },
                },
            }),
        ...(packaged &&
            !(dynamic.includes('classifiers') || classifiers.some((classifier) => classifier.startsWith('Private ::'))) && {
                'nx-release-publish': {
                    options: { publish: ['uv', 'publish', ...option('--index', workspace.index)], preview: ['--dry-run'], credential: 'ACTIONS_ID_TOKEN_REQUEST_URL' },
                    dependsOn: ['build--uv'],
                    metadata: { description: 'Publishes the distributions build--uv wrote with uv publish through trusted publishing, where GitHub Actions grants an OIDC token', help: { command: 'uv publish --help', example: { options: { dryRun: true } } } },
                },
            }),
    };
    return { checks, targets, patterns: [...leaves.map((leaf) => posix.join(Glob.escape(leaf), '**', '__pycache__')), ...(owner ? [Glob.escape(posix.join(root, '.venv'))] : [])] };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/uv.lock', function* (locks, workspace) {
    const { workspaceRoot, options } = workspace;
    const { environmentPath } = yield* Schema.decodeUnknownEffect(Options)(options);
    const installed = Array.fromNullishOr(yield* Effect.promise(() => which('uv', { nothrow: true })));
    const read = (lock: string) =>
        Effect.map(readWorkspace(workspaceRoot, lock), (uv) => ({
            ...Struct.pick(uv, ['sources', 'warnings']),
            installed,
            members: uv.projects.map((member) => ({ lock, ...Struct.pick(member, ['name', 'root', 'dependencies']), ...inferTargets(uv, member, options.outputPath, environmentPath) })),
        }));
    const workspaces = yield* workspace.forEach(locks, (lock) => workspace.memoize(lock, read(lock), () => Effect.succeed(installed)));
    const members = workspaces.flatMap(([, uv]) => uv.members);
    const roots = new Set(members.map(Struct.get('root')));
    const globs = Array.dedupe(members.flatMap(({ checks }) => checks.flatMap(Struct.get('patterns'))));
    const files = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspaceRoot, globs));
    const populated = new Set(globs.filter((_, index) => Array.isReadonlyArrayNonEmpty(files[index] ?? [])));
    const [shallowest = ''] = Array.sortWith(locks, (lock) => ancestorDirectories(lock).length, Order.Number);
    return members.map(({ lock, name, root, dependencies, checks, patterns, targets }) => {
        const applicable = checks.filter((check) => !populated.isDisjointFrom(new Set(check.patterns)));
        const folders = Array.cartesianWith(Array.take(applicable, 1), Array.fromNullishOr(environmentPath), (_, at) => ({ variable: 'NX_WORKSPACE_ROOT', segments: at.split('/') }));
        const commands = root === posix.dirname(shallowest) ? [['uv', 'cache', 'prune']] : [];
        const prunes = commands.length > 0 ? 'Removes the unused entries and cached environments of the uv cache every uv root of the workspace shares with uv cache prune, on the uv root nearest the workspace root alone, and ' : '';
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
                            ...Record.fromIterableWith(applicable, ({ target, row }) => [target, row]),
                            ...(folders.length + commands.length + patterns.length > 0 && {
                                'clean--uv': {
                                    options: { commands, cwd: root },
                                    configurations: { cache: { folders, patterns } },
                                    metadata: { description: `${prunes}under configuration cache empties the folder environmentPath names for the project (its environments and the caches of its checkers and tests) and removes each __pycache__ folder under a project holding no other and the .venv a uv root syncs` },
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
