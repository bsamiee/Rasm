import { posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Effect, FileSystem, Glob, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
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

const Options = Schema.Struct({ outputPath: Schema.String, environmentPath: Schema.String }).mapFields(Struct.map(Schema.optionalKey));

// --- [OPERATIONS] ----------------------------------------------------------------------

const option = (name: string, value: string | undefined): readonly string[] => (value === undefined ? [] : [name, value]);

const input = (folder: string, ...globs: readonly string[]) => posix.join('{workspaceRoot}', escapeGlob(folder), ...globs);

const inferTargets = (workspace: Workspace, member: Workspace['projects'][number], { outputPath, environmentPath }: typeof Options.Type) => {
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
    const mypy = {
        cwd: base,
        paths: workspace.leaves.filter((leaf) => leaf === root),
        sources: ['*.py', '*.pyi'],
        matches: ['*.py', '*.pyi'],
        configs: ['mypy.ini', '.mypy.ini', MANIFEST, 'setup.cfg'],
        variables: ['MYPYPATH'],
        leading: Array.empty<string>(),
        trailing: Array.empty<string>(),
        loads: (kind: string) => kind !== 'refurb.plugins',
        resolves: true,
    };
    const checkers = {
        'check--ty': {
            ...mypy,
            command: Array.make('ty', 'check'),
            cwd: workspace.root,
            paths: owner ? workspace.leaves : [],
            configs: ['ty.toml', MANIFEST],
            variables: ['TY_UV', 'TY_CONFIG_FILE'],
            description: 'Type-checks every member of the uv workspace in one ty check run',
        },
        'check--mypy': {
            ...mypy,
            command: Array.make('mypy'),
            trailing: [...python, ...option('--cache-dir', cache('mypy'))],
            description: 'Type-checks the member with mypy and the plugins its configuration loads',
        },
        'check--refurb': {
            ...mypy,
            command: Array.make('refurb'),
            leading: [...option('--config-file', configuration('refurb')), ...python],
            trailing: [...(environmentPath === undefined ? [] : ['--']), ...option('--cache-dir', cache('refurb'))],
            loads: () => true,
            description: 'Reports the findings of the member with refurb over a mypy build',
        },
        'check--vulture': {
            ...mypy,
            command: Array.make('vulture'),
            leading: option('--config', configuration('vulture')),
            sources: ['*.py'],
            matches: ['*.py'],
            configs: [MANIFEST],
            variables: [],
            resolves: false,
            description: 'Reports the code of the member nothing reads with vulture, under the nearest [tool.vulture] table',
        },
        'test--pytest': {
            ...mypy,
            command: Array.make('pytest'),
            trailing: option(
                '-o',
                UndefinedOr.map(environmentPath, (at) => `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', at, '.pytest_cache')}`),
            ),
            cwd: workspace.root,
            sources: ['*'],
            matches: member.tests,
            configs: [...Record.keys(PYTEST), 'conftest.py'],
            variables: ['PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'],
            description: 'Runs the member tests with pytest',
        },
    };
    const checks = Record.filterMap(
        Record.filter(checkers, ({ paths }) => paths.length > 0),
        ({ command, cwd, paths, sources, matches, configs, variables, leading, trailing, loads, resolves, description }) =>
            Result.map(member.environment(Array.headNonEmpty(command), loads), ({ group, selection, projects }) => {
                const environment = UndefinedOr.map(environmentPath, (at) => posix.join(at, group ?? '.venv'));
                const outside = isContainedRelativePath(posix.relative(workspace.root, cwd)) ? [] : ['--project', posix.relative(cwd, workspace.root)];
                const run = ['uv', 'run', '--frozen', '--no-active', environment === undefined ? '--isolated' : '--exact', ...outside, ...selection, '--all-extras', '--no-default-groups', ...option('--group', group)];
                const target: TargetConfiguration = {
                    executor: 'nx:run-commands',
                    options: { command: [...run, ...command, ...leading, ...paths.map((at) => posix.relative(cwd, at) || '.'), ...trailing], cwd, ...(environment !== undefined && { env: { UV_PROJECT_ENVIRONMENT: posix.relative(workspace.root, environment) } }) },
                    cache: true,
                    inputs: [
                        ...Array.cartesianWith(paths, sources, (at, glob) => input(at, '**', glob)),
                        ...exclusions,
                        ...Array.cartesianWith(Array.dedupe([cwd, ...paths].flatMap((at) => ancestorDirectories(posix.join(at, '*')))), configs, (at, file) => input(at, file)),
                        ...variables.map((env) => ({ env })),
                        { runtime: `uv --color never python find --show-version --directory ${quoteShellArg(workspace.root)}` },
                        ...resolution,
                        ...(resolves
                            ? [
                                  'platform',
                                  '^default',
                                  ...(projects.length === 0
                                      ? []
                                      : [
                                            { input: 'default', projects },
                                            { input: 'default', projects, dependencies: true },
                                        ]),
                              ]
                            : []),
                    ],
                    metadata: { description, help: { command: `uv run ${command.join(' ')} --help`, example: {} } },
                };
                return { target, patterns: Array.cartesianWith(paths, matches, (at, file) => posix.join(escapeGlob(at), '**', file)) };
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
                options: { command: ['uv', 'build', '--package', name, '--no-sources', ...(outputPath === undefined ? [] : ['--out-dir', posix.relative(workspace.root, outputPath), '--clear', '--no-create-gitignore'])], cwd: workspace.root },
                cache: true,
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
    return { checks, targets, patterns: [...mypy.paths.map((leaf) => posix.join(Glob.escape(leaf), '**', '__pycache__')), ...(owner ? [Glob.escape(posix.join(root, '.venv'))] : [])] };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/uv.lock', function* (locks, workspace) {
    const settings = yield* Schema.decodeEffect(Options)(workspace.options);
    const fs = yield* FileSystem.FileSystem;
    const paths = yield* Effect.forEach(Array.fromNullishOr(yield* Effect.promise(() => which('uv', { nothrow: true }))), (at) => fs.realPath(at));
    const binary = yield* Effect.forEach(paths, (at) => Effect.map(fs.stat(at), ({ size, mtime }) => `${at} ${size} ${Option.getOrUndefined(mtime)?.valueOf()}`));
    const read = (lock: string) =>
        Effect.map(readWorkspace(workspace.workspaceRoot, lock), (uv) => ({
            sources: uv.sources,
            warnings: uv.warnings,
            members: uv.projects.map((member) => ({ lock, name: member.name, root: member.root, dependencies: member.dependencies, ...inferTargets(uv, member, settings) })),
        }));
    const workspaces = yield* workspace.forEach(locks, (lock) => workspace.memoize(lock, read(lock), () => Effect.succeed(binary)));
    const members = workspaces.flatMap(([, uv]) => uv.members);
    const roots = new Set(members.map(Struct.get('root')));
    const globs = Array.dedupe(members.flatMap(({ checks }) => Record.values(checks).flatMap(Struct.get('patterns'))));
    const files = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspace.workspaceRoot, globs));
    const populated = new Set(globs.filter((_, index) => Array.isReadonlyArrayNonEmpty(files[index] ?? [])));
    const shallowest = Array.isReadonlyArrayNonEmpty(locks)
        ? Array.min(
              locks,
              Order.mapInput(Order.Number, (lock: string) => ancestorDirectories(lock).length),
          )
        : '';
    return members.map(({ lock, name, root, dependencies, checks, patterns, targets }) => {
        const applicable = Record.filter(checks, (check) => !populated.isDisjointFrom(new Set(check.patterns)));
        const folders = Record.isEmptyRecord(applicable) ? [] : Array.fromNullishOr(settings.environmentPath).map((at) => ({ variable: 'NX_WORKSPACE_ROOT', segments: at.split('/') }));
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
                            ...Record.map(applicable, Struct.get('target')),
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
