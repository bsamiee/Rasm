import { join, posix } from 'node:path';
import { type CreateNodesResultArray, escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, mergeTargetConfigurations } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { Array, Record, Schema, String, Struct } from 'effect';
import type { execute } from '#/executors/cargo/executor';
import { type CargoWorkspace, MANIFEST, readWorkspaces } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMPILER_FLAGS = ['--locked', '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const SOURCES: NonNullable<TargetConfiguration['inputs']> = ['default', '^default'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspacePath = (at: string) => posix.join('{workspaceRoot}', at);

const cargoTarget = (help: string, description: string, options: typeof execute.options.Encoded, extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
    executor: 'cargo',
    options,
    inputs: SOURCES,
    metadata: { description, help: { command: `cargo ${help} --help`, example: { args: ['--verbose'] } } },
    ...extra,
});

const workspaceTargets = ({ root: cwd, members, lock, configs, deny, sheared, collected, libraries }: CargoWorkspace): Record<string, TargetConfiguration> => {
    const graph = [...Array.dedupe([...members.map(Struct.get('manifest_path')), posix.join(cwd, MANIFEST)]), lock, ...configs].map(workspacePath);
    const linted = libraries.length > 0;
    const shear = (suffix: readonly string[], description: string) => ({
        executor: 'nx:run-commands',
        options: { cwd, command: ['cargo', 'shear', '--locked', '--deny-warnings', ...members.flatMap(({ name }) => ['--package', name]), ...suffix] },
        inputs: [...graph, ...members.map(({ root }) => workspacePath(posix.join(root, '**/*.rs'))), { runtime: 'cargo shear --version' }],
        metadata: { description, help: { command: 'cargo shear --help', example: { args: ['--expand'] } } },
    });
    return {
        ...(deny.length > 0 &&
            Record.map({ 'check--cargo-deny': ['bans', 'licenses', 'sources'], 'check--cargo-deny-advisories': ['advisories'] }, (checks) => ({
                cache: true,
                executor: 'nx:run-commands',
                options: { cwd, command: ['cargo', 'deny', '--locked', '--workspace', 'check', '--deny', 'warnings', ...checks] },
                inputs: [...graph, ...deny.map(workspacePath), { runtime: 'cargo deny --version' }],
                metadata: { description: `Reports the cargo-deny ${checks.join(', ')} findings of the workspace graph with cargo deny check, failing on any warning, outside the Cargo batch as it reads the whole graph once`, help: { command: 'cargo deny check --help', example: { args: ['--show-stats'] } } },
            }))),
        ...(sheared && {
            'check--cargo-shear': { cache: true, ...shear([], 'Reports the dependencies no source of a workspace member names and the source files no module tree links, with cargo shear over every member, failing on any warning') },
            'fix--cargo-shear': shear(['--fix'], 'Removes the dependencies no source of a workspace member names with cargo shear --fix over every member'),
        }),
        'upgrade--cargo': {
            inputs: graph,
            metadata: { description: 'Moves every dependency requirement to its newest release, prereleases above a stable line included, with cargo upgrade, then the lock with cargo update', help: { command: 'cargo upgrade --help', example: { options: { dryRun: true } } } },
        },
        'clean--cargo': {
            options: { commands: [['cargo', 'clean']], cwd },
            configurations: { cache: { commands: [['cargo', 'clean'], ...(collected ? [['cargo', 'clean', 'gc', '--max-download-age=0 seconds']] : [])], folders: linted ? [{ variable: 'DYLINT_DRIVER_PATH', home: ['.dylint_drivers'] }] : [] } },
            parallelism: false,
            metadata: {
                description: [
                    'Removes the build folder of the workspace with cargo clean',
                    ...(collected ? ['under configuration cache deletes every registry and git download under $CARGO_HOME with cargo clean gc --max-download-age="0 seconds"'] : []),
                    ...(linted ? ['under configuration cache empties the Dylint drivers folder DYLINT_DRIVER_PATH names, ~/.dylint_drivers where it is unset'] : []),
                ].join(', and '),
                help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } },
            },
        },
    };
};

const crateProject = (workspace: CargoWorkspace, { name, root, version, publish, targets, versioned, registry, built, products, packages, packable, linted, strategies, ...crate }: CargoWorkspace['members'][number], roots: readonly string[], stated: TargetConfiguration['inputs']) => {
    const { implicitDependencies = [], tags = [], targets: declared = {} } = crate.metadata?.nx ?? {};
    const { root: cwd, profiles, lock, unification } = workspace;
    const manifest = posix.join(cwd, MANIFEST);
    const folders = Array.dedupe(targets.map(({ src_path }) => posix.dirname(src_path)));
    const read = [...folders.map((at) => posix.join(at, '**/*')), ...Array.fromNullishOr(crate.readme).map((at) => posix.join(root, at))];
    const linked = Array.intersection(
        roots,
        crate.dependencies.flatMap(({ path = [] }) => path),
    );
    const selected = { cwd, packages: { [name]: root }, ...(unification === 'selected' && { process: name }) };
    const kinds = new Set(targets.flatMap(Struct.get('kind')));
    const features = [...(kinds.has('example') ? [...(built.some((kind) => kind !== 'bin') ? ['--lib'] : []), '--bins', '--tests', '--benches'] : ['--all-targets']), '--all-features'];
    const plain = workspace.nextest.length === 0;
    const tested = targets.some(Struct.get('test'));
    const documented = targets.some(Struct.get('doctest'));
    const outputs = (profile: string) => workspace.artifacts.flatMap((artifacts) => products.map(({ folder, file }) => workspacePath(posix.join(artifacts, ...folder, profile, file))));
    const install = Array.prependAll(['install', '--path', posix.relative(cwd, root) || '.', ...COMPILER_FLAGS], workspace.toolchain);
    const checked = Array.make([...features, ...COMPILER_FLAGS], ...strategies.map((strategy) => [...features, '--profile', strategy, ...COMPILER_FLAGS]));
    const linting = workspace.libraries.length > 0;
    const cleaned = ['dev', 'release', ...profiles];
    const packed = workspace.artifacts.filter(() => versioned && packable).map((artifacts) => workspacePath(posix.join(artifacts, 'package', `${name}-${version}.crate`)));
    const inferred: Record<string, TargetConfiguration> = {
        ...(built.length > 0 && {
            'build--cargo': cargoTarget(
                'build',
                `Builds ${name} with cargo build from the committed Cargo.lock`,
                { ...selected, commands: [{ args: ['build', ...COMPILER_FLAGS] }], outputs: outputs('debug') },
                {
                    ...(workspace.artifacts.length > 0 && { cache: true }),
                    outputs: outputs('debug').map((_, index) => `{options.outputs.${index}}`),
                    configurations: Record.fromIterableWith(['release', ...profiles], (profile) => [profile, { commands: [{ args: ['build', ...COMPILER_FLAGS, '--profile', profile] }], outputs: outputs(profile) }]),
                },
            ),
        }),
        ...(!plain &&
            tested && {
                'test--nextest': cargoTarget(
                    'nextest run',
                    `Tests ${name} with cargo nextest run`,
                    {
                        ...selected,
                        suites: true,
                        commands: [{ args: ['nextest', 'run', '--locked', '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'], env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' } }],
                    },
                    { executor: 'nextest', cache: true, inputs: [...SOURCES, ...workspace.nextest.map(workspacePath), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }] },
                ),
            }),
        ...((documented || (plain && tested)) && {
            'test--cargo': cargoTarget('test', plain ? `Tests ${name} with cargo test` : `Runs the documentation tests of ${name} with cargo test --doc`, { ...selected, commands: [{ args: ['test', ...(plain ? [] : ['--doc']), '--locked'] }] }, { cache: true }),
        }),
        ...(linting && {
            'check--dylint': cargoTarget(
                'dylint',
                `Reports the Dylint findings of ${name} with cargo dylint`,
                { ...selected, commands: Array.map(checked, (selection) => ({ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), trailing: ['--', ...selection] })) },
                { cache: true, inputs: [...SOURCES, ...workspace.libraries, { env: 'DYLINT_RUSTFLAGS' }, { runtime: 'cargo dylint --version' }] },
            ),
            'fix--dylint': cargoTarget('dylint', `Applies the Dylint suggestions for ${name} with cargo dylint --fix`, { ...selected, commands: [{ args: ['dylint', '--all', '--fail-on-no-libraries', '--fix'], trailing: ['--', '--allow-dirty', ...features, ...COMPILER_FLAGS] }] }),
        }),
        'check--rustdoc': cargoTarget('doc', `Reports the rustdoc lint findings of ${name} under every feature with cargo doc --no-deps --all-features`, { ...selected, commands: [{ args: ['doc', '--no-deps', '--all-features', ...COMPILER_FLAGS] }] }, { cache: true }),
        'check--clippy': cargoTarget('clippy', `Reports the clippy findings of ${name} with cargo clippy`, { ...selected, commands: Array.map(checked, (selection) => ({ args: Array.make('clippy', ...selection) })) }, { cache: true, inputs: [...SOURCES, ...linted.map(workspacePath), { env: 'CLIPPY_CONF_DIR' }] }),
        'fix--clippy': cargoTarget('clippy --fix', `Applies the clippy suggestions for ${name} with cargo clippy --fix`, { ...selected, commands: [{ args: ['clippy', '--fix', '--allow-dirty', ...features, ...COMPILER_FLAGS] }] }),
        ...(kinds.has('bin') &&
            !kinds.has('test') && {
                'install--cargo': cargoTarget(
                    'install',
                    `Installs the binaries of ${name} into Cargo's install root with cargo install --path, building in the workspace target folder, in release unless a configuration names a profile`,
                    { cwd, commands: [{ args: install }] },
                    { configurations: Record.fromIterableWith(profiles, (profile) => [profile, { commands: [{ args: [...install, '--profile', profile] }] }]) },
                ),
            }),
        'clean--cargo': {
            options: { commands: cleaned.map((profile) => ['cargo', 'clean', '--package', name, '--profile', profile, '--locked']), cwd },
            configurations: {},
            parallelism: false,
            metadata: { description: `Removes the build artifacts of ${name} in profiles ${cleaned.join(', ')} with cargo clean --profile`, help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } } },
        },
        ...(packed.length > 0 && {
            'pack--cargo': cargoTarget(
                'package',
                `Packs ${name} into a .crate archive with cargo package beside the workspace crates it depends on, without the verification build`,
                { cwd, packages: { ...packages, [name]: root }, process: name, commands: [{ args: ['package', '--no-verify', '--locked'] }] },
                { cache: true, outputs: packed },
            ),
            'attach--gh': { dependsOn: ['pack--cargo'] },
        }),
        ...(versioned &&
            publish?.length !== 0 && {
                'nx-release-publish': {
                    options: { cwd, package: name, packages, ...registry },
                    dependsOn: ['^nx-release-publish'],
                    inputs: SOURCES,
                    metadata: { description: `Publishes ${name} with cargo publish at the version nx release tagged at the checked-out commit, skipping a version the sparse index of its registry lists`, help: { command: 'cargo publish --help', example: { options: { dryRun: true } } } },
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
        implicitDependencies: [...implicitDependencies, ...linked.map((at) => `directory:${escapeGlob(at)}`)],
        ...(versioned && { release: { version: { versionActionsOptions: { workspace: manifest, lock, ...registry } } } }),
        tags: ['technology:rust', ...tags],
        targets: Record.union(inferred, declared, (row, own) => mergeTargetConfigurations(own, row)),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, `**/${MANIFEST}`, Schema.Struct({}), function* (manifests, _, workspace) {
    const workspaces = yield* readWorkspaces(manifests, workspace);
    const roots = workspaces.flatMap(({ members }) => members.map(Struct.get('root')));
    return workspaces.map((cargo): CreateNodesResultArray[number] => {
        const crates = Record.fromIterableWith(cargo.members, (crate) => [crate.root, crateProject(cargo, crate, roots, getNamedInputs(join(workspace.workspaceRoot, crate.root), workspace)['default'])]);
        return [posix.join(cargo.root, MANIFEST), { projects: { ...(workspace.isProject(cargo.root) && { [cargo.root]: { metadata: { technologies: ['rust'] }, targets: workspaceTargets(cargo) } }), ...crates } }];
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
