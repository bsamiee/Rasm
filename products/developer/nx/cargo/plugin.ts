import { join, posix } from 'node:path';
import { type CreateNodesResultArray, escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, mergeTargetConfigurations } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { Array, type Effect, Record, String, Struct } from 'effect';
import type { execute } from '#/executors/cargo/executor';
import { MANIFEST, readWorkspaces } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type CargoWorkspace = Effect.Success<ReturnType<typeof readWorkspaces>>[number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMPILER_FLAGS = ['--locked', '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const SOURCES = ['default', '^default'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspacePath = (at: string) => posix.join('{workspaceRoot}', at);

const cargoTarget = (help: string, options: typeof execute.options.Encoded, extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
    executor: 'cargo',
    options,
    inputs: SOURCES,
    metadata: { help: { command: `cargo ${help} --help`, example: { args: ['--verbose'] } } },
    ...extra,
});

const workspaceTargets = ({ root: cwd, members, lock, configs, deny, sheared, collected, libraries }: CargoWorkspace): Record<string, TargetConfiguration> => {
    const graph = [...Array.dedupe([...members.map(Struct.get('manifest_path')), posix.join(cwd, MANIFEST)]), lock, ...configs].map(workspacePath);
    const linted = libraries.length > 0;
    const shear = (...suffix: readonly string[]) => ({
        executor: 'nx:run-commands',
        options: { cwd, command: ['cargo', 'shear', '--locked', '--deny-warnings', ...members.flatMap(({ name }) => ['--package', name]), ...suffix] },
        inputs: [...graph, ...members.map(({ root }) => workspacePath(posix.join(root, '**/*.rs'))), { runtime: 'cargo shear --version' }],
        metadata: { help: { command: 'cargo shear --help', example: { args: ['--expand'] } } },
    });
    return {
        ...(deny.length > 0 &&
            Record.map({ 'check--cargo-deny': ['bans', 'licenses', 'sources'], 'check--cargo-deny-advisories': ['advisories'] }, (checks) => ({
                cache: true,
                executor: 'nx:run-commands',
                options: { cwd, command: ['cargo', 'deny', '--locked', '--workspace', 'check', '--deny', 'warnings', ...checks] },
                inputs: [...graph, ...deny.map(workspacePath), { runtime: 'cargo deny --version' }],
                metadata: { help: { command: 'cargo deny check --help', example: { args: ['--show-stats'] } } },
            }))),
        ...(sheared && {
            'check--cargo-shear': { cache: true, ...shear() },
            'fix--cargo-shear': shear('--fix'),
        }),
        ...(linted && {
            'upgrade--dylint': {
                executor: '@rasm/nx:upgrade',
                options: { cwd, commands: [{ apply: ['cargo', 'dylint', 'upgrade', '--quiet'] }] },
                inputs: graph,
                metadata: {
                    description: 'Moves clippy_utils and the toolchain channel together to the newest clippy_utils release, the nightly its rust-clippy commit builds on',
                    help: { command: 'cargo dylint upgrade --help', example: { options: { dryRun: true } } },
                },
            },
        }),
        'upgrade--cargo': {
            ...(linted && { dependsOn: ['upgrade--dylint'] }),
            inputs: graph,
            metadata: { help: { command: 'cargo upgrade --help', example: { options: { dryRun: true } } } },
        },
        'clean--cargo': {
            options: { commands: [['cargo', 'clean']], cwd },
            configurations: { cache: { commands: [['cargo', 'clean'], ...(collected ? [['cargo', 'clean', 'gc', '--max-download-age=0 seconds']] : [])], folders: linted ? [{ variable: 'DYLINT_DRIVER_PATH', home: '.dylint_drivers' }] : [] } },
            parallelism: false,
            metadata: {
                description: `Removes the build folder of the workspace${collected ? ', and under configuration cache every registry and git download of CARGO_HOME' : ''}`,
                help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } },
            },
        },
    };
};

const crateProject = (workspace: CargoWorkspace, { name, root, version, publish, targets, versioned, registry, built, products, packages, packable, linted, strategies, ...crate }: CargoWorkspace['members'][number], roots: ReadonlySet<string>, stated: TargetConfiguration['inputs']) => {
    const { implicitDependencies = [], tags = [], targets: declared = {} } = crate.metadata?.nx ?? {};
    const { root: cwd, profiles, lock, unification } = workspace;
    const folders = Array.dedupe(targets.map(({ src_path }) => posix.dirname(src_path)));
    const read = [...folders.map((at) => posix.join(at, '**/*')), ...Array.fromNullishOr(crate.readme).map((at) => posix.join(root, at))];
    const selected = { cwd, packages: { [name]: root }, ...(unification === 'selected' && { process: name }) };
    const kinds = new Set(targets.flatMap(Struct.get('kind')));
    const features = [...(kinds.has('example') ? [...(built.some((kind) => kind !== 'bin') ? ['--lib'] : []), '--bins', '--tests', '--benches'] : ['--all-targets']), '--all-features'];
    const plain = workspace.nextest.length === 0;
    const tested = targets.some(Struct.get('test'));
    const outputs = (profile: string) => workspace.artifacts.flatMap((artifacts) => products.map(({ folder, file }) => workspacePath(posix.join(artifacts, ...folder, profile, file))));
    const install = Array.prependAll(['install', '--path', posix.relative(cwd, root) || '.', ...COMPILER_FLAGS], workspace.toolchain);
    const checked = Array.make([...features, ...COMPILER_FLAGS], ...strategies.map((strategy) => [...features, '--profile', strategy, ...COMPILER_FLAGS]));
    const cleaned = ['dev', 'release', ...profiles];
    const packed = workspace.artifacts.filter(() => versioned && packable).map((artifacts) => workspacePath(posix.join(artifacts, 'package', `${name}-${version}.crate`)));
    const inferred: Record<string, TargetConfiguration> = {
        ...(built.length > 0 && {
            'build--cargo': cargoTarget(
                'build',
                { ...selected, commands: [{ args: ['build', ...COMPILER_FLAGS] }], outputs: outputs('debug') },
                {
                    ...(workspace.artifacts.length > 0 && { cache: true }),
                    configurations: Record.fromIterableWith(['release', ...profiles], (profile) => [profile, { commands: [{ args: ['build', ...COMPILER_FLAGS, '--profile', profile] }], outputs: outputs(profile) }]),
                },
            ),
        }),
        ...(!plain &&
            tested && {
                'test--nextest': cargoTarget(
                    'nextest run',
                    {
                        ...selected,
                        suites: true,
                        commands: [{ args: ['nextest', 'run', '--locked', '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'], env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' } }],
                    },
                    { executor: 'nextest', cache: true, inputs: [...SOURCES, ...workspace.nextest.map(workspacePath), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }] },
                ),
            }),
        ...((targets.some(Struct.get('doctest')) || (plain && tested)) && {
            'test--cargo': cargoTarget('test', { ...selected, commands: [{ args: ['test', ...(plain ? [] : ['--doc']), '--locked'] }] }, { cache: true }),
        }),
        ...(workspace.libraries.length > 0 && {
            'check--dylint': cargoTarget(
                'dylint',
                { ...selected, commands: Array.map(checked, (selection) => ({ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), trailing: ['--', ...selection] })) },
                { cache: true, inputs: [...SOURCES, ...workspace.libraries, { env: 'DYLINT_RUSTFLAGS' }, { runtime: 'cargo dylint --version' }] },
            ),
            'fix--dylint': cargoTarget('dylint', { ...selected, commands: [{ args: ['dylint', '--all', '--fail-on-no-libraries', '--fix'], trailing: ['--', '--allow-dirty', ...features, ...COMPILER_FLAGS] }] }),
        }),
        'check--rustdoc': cargoTarget('doc', { ...selected, commands: [{ args: ['doc', '--no-deps', '--all-features', ...COMPILER_FLAGS] }] }, { cache: true }),
        'check--clippy': cargoTarget('clippy', { ...selected, commands: Array.map(checked, (selection) => ({ args: Array.make('clippy', ...selection) })) }, { cache: true, inputs: [...SOURCES, ...linted.map(workspacePath), { env: 'CLIPPY_CONF_DIR' }] }),
        'fix--clippy': cargoTarget('clippy --fix', { ...selected, commands: [{ args: ['clippy', '--fix', '--allow-dirty', ...features, ...COMPILER_FLAGS] }] }),
        ...(kinds.has('bin') &&
            !kinds.has('test') && {
                'install--cargo': cargoTarget('install', { cwd, commands: [{ args: install }] }, { configurations: Record.fromIterableWith(profiles, (profile) => [profile, { commands: [{ args: [...install, '--profile', profile] }] }]) }),
            }),
        'clean--cargo': {
            options: { commands: cleaned.map((profile) => ['cargo', 'clean', '--package', name, '--profile', profile, '--locked']), cwd },
            configurations: {},
            parallelism: false,
            metadata: { help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } } },
        },
        ...(packed.length > 0 && {
            'pack--cargo': cargoTarget('package', { cwd, packages: { ...packages, [name]: root }, process: name, commands: [{ args: ['package', '--no-verify', '--locked'] }] }, { cache: true, outputs: packed }),
        }),
        ...(versioned &&
            publish?.length !== 0 && {
                'nx-release-publish': {
                    options: { cwd, package: name, packages, ...registry },
                    inputs: SOURCES,
                    metadata: { help: { command: 'cargo publish --help', example: { options: { dryRun: true } } } },
                },
            }),
        ...(root === cwd && workspaceTargets(workspace)),
    };
    return {
        name: String.kebabToSnake(name),
        metadata: { technologies: ['rust'] },
        namedInputs: {
            default: [...(stated ?? (folders.includes(root) ? ['{projectRoot}/**/*'] : [posix.join('{projectRoot}', MANIFEST), ...read.map(workspacePath)])), ...workspace.inputs.map(workspacePath), { runtime: 'rustc -vV' }, ...workspace.compiler.map((env) => ({ env }))],
        },
        implicitDependencies: [...implicitDependencies, ...Array.dedupe(crate.dependencies.flatMap(({ path = [] }) => path).filter((at) => roots.has(at))).map((at) => `directory:${escapeGlob(at)}`)],
        ...(versioned && { release: { version: { versionActionsOptions: { workspace: posix.join(cwd, MANIFEST), lock, ...registry } } } }),
        tags: ['technology:rust', ...tags],
        targets: Record.union(inferred, declared, (row, own) => mergeTargetConfigurations(own, row)),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, `**/${MANIFEST}`, function* (manifests, workspace) {
    const workspaces = yield* readWorkspaces(manifests, workspace);
    const roots = new Set(workspaces.flatMap(({ members }) => members.map(Struct.get('root'))));
    return workspaces.map((cargo): CreateNodesResultArray[number] => {
        const crates = Record.fromIterableWith(cargo.members, (crate) => [crate.root, crateProject(cargo, crate, roots, getNamedInputs(join(workspace.workspaceRoot, crate.root), workspace)['default'])]);
        return [posix.join(cargo.root, MANIFEST), { projects: { ...(workspace.isProject(cargo.root) && { [cargo.root]: { metadata: { technologies: ['rust'] }, targets: workspaceTargets(cargo) } }), ...crates } }];
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
