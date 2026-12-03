import { posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { mergeTargetConfigurations } from '@nx/devkit/internal';
import { Array, Option, Record, String } from 'effect';
import type { execute } from '#/executors/cargo/executor';
import { MANIFEST, type Member, Target, type Workspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCKED = '--locked';
const COMPILED = [LOCKED, '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const SOURCES: NonNullable<TargetConfiguration['inputs']> = ['default', '^default'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const version = (tool: string) => ({ runtime: `cargo ${tool} --version` });

const cargoTarget = (help: string, description: string, options: typeof execute.options.Encoded, extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
    executor: 'cargo',
    options,
    inputs: SOURCES,
    metadata: { description, help: { command: `cargo ${help} --help`, example: { args: ['--verbose'] } } },
    ...extra,
});

const crateInputs = (workspace: Workspace, { crate, root }: Member, stated: TargetConfiguration['inputs']): NonNullable<TargetConfiguration['inputs']> => {
    const folders = Array.dedupe(crate.targets.map(({ src_path }) => posix.dirname(src_path)));
    const read = [...folders.map((at) => posix.join(at, '**/*')), ...Array.fromNullishOr(crate.readme).map((at) => posix.join(root, at))];
    const unified = workspace.unification === 'workspace' ? workspace.members.map((member) => member.crate.manifest_path) : [];
    return [
        ...(stated ?? (folders.includes(root) ? ['{projectRoot}/**/*'] : [posix.join('{projectRoot}', MANIFEST), ...Array.cartesianWith(['{workspaceRoot}'], read, posix.join)])),
        ...Array.cartesianWith(['{workspaceRoot}'], [workspace.lock, posix.join(workspace.root, MANIFEST), ...unified, ...workspace.configs], posix.join),
        { runtime: 'rustc -vV' },
        ...workspace.compiler.map((env) => ({ env })),
    ];
};

const crateTargets = (workspace: Workspace, { crate, root, linted, strategies, packages, versioned, packable, registry }: Member): Record<string, TargetConfiguration> => {
    const selected = { cwd: workspace.root, packages: { [crate.name]: root }, ...(workspace.unification === 'selected' && { process: crate.name }) };
    const kinds = [...(crate.targets.some(Target.example) ? [...(crate.targets.some(Target.library) ? ['--lib'] : []), '--bins', '--tests', '--benches'] : ['--all-targets']), '--all-features'];
    const plain = Option.isNone(workspace.nextest);
    const tested = crate.targets.some(({ test }) => test);
    const documented = crate.targets.some(({ doctest }) => doctest);
    const products = crate.targets.filter(Target.own).flatMap(workspace.uplifted);
    const outputs = (profile: string) => Option.toArray(workspace.targetDirectory).flatMap((artifacts) => products.map(({ folder, file }) => posix.join('{workspaceRoot}', artifacts, ...folder, profile, file)));
    const debug = outputs('debug');
    const profiles = ['release', ...workspace.profiles];
    const install = Array.prependAll(['install', '--path', posix.relative(workspace.root, root) || '.', ...COMPILED], workspace.toolchain);
    const checked = Array.make([...kinds, ...COMPILED], ...strategies.map((name) => [...kinds, '--profile', name, ...COMPILED]));
    const linting = workspace.libraries.length > 0;
    const cleaned = ['dev', ...profiles];
    const packed = Option.map(
        Option.filter(workspace.targetDirectory, () => versioned && packable),
        (artifacts) =>
            cargoTarget(
                'package',
                `Packs ${crate.name} into a .crate archive with cargo package beside the workspace crates it depends on, without the verification build`,
                { cwd: workspace.root, packages: { ...packages, [crate.name]: root }, process: crate.name, commands: [{ args: ['package', '--no-verify', LOCKED] }] },
                { cache: true, outputs: [posix.join('{workspaceRoot}', artifacts, 'package', `${crate.name}-${crate.version}.crate`)] },
            ),
    );
    return {
        ...(crate.targets.some(Target.own) && {
            'build--cargo': cargoTarget(
                'build',
                `Builds ${crate.name} with cargo build from the committed Cargo.lock`,
                { ...selected, commands: [{ args: ['build', ...COMPILED] }], outputs: debug },
                {
                    ...(Option.isSome(workspace.targetDirectory) && { cache: true }),
                    outputs: debug.map((_, index) => `{options.outputs.${index}}`),
                    configurations: Record.fromIterableWith(profiles, (profile) => [profile, { commands: [{ args: ['build', ...COMPILED, '--profile', profile] }], outputs: outputs(profile) }] as const),
                },
            ),
        }),
        ...(!plain &&
            tested && {
                'test--nextest': cargoTarget(
                    'nextest run',
                    `Tests ${crate.name} with cargo nextest run`,
                    {
                        ...selected,
                        suites: true,
                        commands: [{ args: ['nextest', 'run', LOCKED, '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'], env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' } }],
                    },
                    { executor: 'nextest', cache: true, inputs: [...SOURCES, ...Array.cartesianWith(['{workspaceRoot}'], Option.toArray(workspace.nextest), posix.join), { env: 'NEXTEST_PROFILE' }, version('nextest')] },
                ),
            }),
        ...((plain ? tested || documented : documented) && {
            'test--cargo': cargoTarget('test', plain ? `Tests ${crate.name} with cargo test` : `Runs the documentation tests of ${crate.name} with cargo test --doc`, { ...selected, commands: [{ args: ['test', ...(plain ? [] : ['--doc']), LOCKED] }] }, { cache: true }),
        }),
        ...(linting && {
            'check--dylint': cargoTarget(
                'dylint',
                `Reports the Dylint findings of ${crate.name} with cargo dylint`,
                { ...selected, commands: Array.map(checked, (selection) => ({ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), trailing: ['--', ...selection] })) },
                { cache: true, inputs: [...SOURCES, ...workspace.libraries, { env: 'DYLINT_RUSTFLAGS' }, version('dylint')] },
            ),
            'fix--dylint': cargoTarget('dylint', `Applies the Dylint suggestions for ${crate.name} with cargo dylint --fix`, { ...selected, commands: [{ args: ['dylint', '--all', '--fail-on-no-libraries', '--fix'], trailing: ['--', '--allow-dirty', ...kinds, ...COMPILED] }] }),
        }),
        'check--rustdoc': cargoTarget('doc', `Reports the rustdoc lint findings of ${crate.name} under every feature with cargo doc --no-deps --all-features`, { ...selected, commands: [{ args: ['doc', '--no-deps', '--all-features', ...COMPILED] }] }, { cache: true }),
        'check--clippy': cargoTarget(
            'clippy',
            `Reports the clippy findings of ${crate.name} with cargo clippy`,
            { ...selected, commands: Array.map(checked, (selection) => ({ args: Array.make('clippy', ...selection) })) },
            { cache: true, inputs: [...SOURCES, ...Array.cartesianWith(['{workspaceRoot}'], linted, posix.join), { env: 'CLIPPY_CONF_DIR' }] },
        ),
        'fix--clippy': cargoTarget('clippy --fix', `Applies the clippy suggestions for ${crate.name} with cargo clippy --fix`, { ...selected, commands: [{ args: ['clippy', '--fix', '--allow-dirty', ...kinds, ...COMPILED] }] }),
        ...(crate.targets.some(Target.binary) &&
            !crate.targets.some(Target.suite) && {
                'install--cargo': cargoTarget(
                    'install',
                    `Installs the binaries of ${crate.name} into Cargo's install root with cargo install --path, building in the workspace target folder, in release unless a configuration names a profile`,
                    { cwd: workspace.root, commands: [{ args: install }] },
                    { configurations: Record.fromIterableWith(workspace.profiles, (profile) => [profile, { commands: [{ args: [...install, '--profile', profile] }] }] as const) },
                ),
            }),
        'clean--cargo': {
            options: { commands: cleaned.map((profile) => ['cargo', 'clean', '--package', crate.name, '--profile', profile, LOCKED]), cwd: workspace.root },
            configurations: {},
            parallelism: false,
            metadata: { description: `Removes the build artifacts of ${crate.name} in profiles ${cleaned.join(', ')} with cargo clean --profile`, help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } } },
        },
        ...Record.getSomes({ 'pack--cargo': packed, 'attach--gh': Option.as(packed, { dependsOn: ['pack--cargo'] }) }),
        ...(versioned &&
            crate.publish?.length !== 0 && {
                'nx-release-publish': {
                    options: { cwd: workspace.root, package: crate.name, packages, ...Record.getSomes({ registry }) },
                    dependsOn: ['^nx-release-publish'],
                    inputs: SOURCES,
                    metadata: { description: `Publishes ${crate.name} with cargo publish at the version nx release tagged at the checked-out commit, skipping a version the sparse index of its registry lists`, help: { command: 'cargo publish --help', example: { options: { dryRun: true } } } },
                },
            }),
    };
};

const workspaceTargets = (workspace: Workspace): Record<string, TargetConfiguration> => {
    const graph = Array.cartesianWith(['{workspaceRoot}'], [...Array.dedupe([...workspace.members.map(({ crate }) => crate.manifest_path), posix.join(workspace.root, MANIFEST)]), workspace.lock, ...workspace.configs], posix.join);
    const [collected, linted] = [workspace.unstable.includes('gc'), workspace.libraries.length > 0];
    const deny = (files: readonly string[]) =>
        Record.map({ 'check--cargo-deny': ['bans', 'licenses', 'sources'], 'check--cargo-deny-advisories': ['advisories'] }, (checks) => ({
            cache: true,
            executor: 'nx:run-commands',
            options: { cwd: workspace.root, command: ['cargo', 'deny', LOCKED, '--workspace', 'check', '--deny', 'warnings', ...checks] },
            inputs: [...graph, ...Array.cartesianWith(['{workspaceRoot}'], files, posix.join), version('deny')],
            metadata: { description: `Reports the cargo-deny ${checks.join(', ')} findings of the workspace graph with cargo deny check, failing on any warning, outside the Cargo batch as it reads the whole graph once`, help: { command: 'cargo deny check --help', example: { args: ['--show-stats'] } } },
        }));
    const shear = (suffix: readonly string[], description: string) => ({
        executor: 'nx:run-commands',
        options: { cwd: workspace.root, command: ['cargo', 'shear', LOCKED, '--deny-warnings', ...workspace.members.flatMap(({ crate }) => ['--package', crate.name]), ...suffix] },
        inputs: [...graph, ...workspace.members.map(({ root }) => posix.join('{workspaceRoot}', root, '**/*.rs')), version('shear')],
        metadata: { description, help: { command: 'cargo shear --help', example: { args: ['--expand'] } } },
    });
    return {
        ...Option.getOrUndefined(Option.map(workspace.deny, deny)),
        ...(workspace.sheared && {
            'check--cargo-shear': { cache: true, ...shear([], 'Reports the dependencies no source of a workspace member names and the source files no module tree links, with cargo shear over every member, failing on any warning') },
            'fix--cargo-shear': shear(['--fix'], 'Removes the dependencies no source of a workspace member names with cargo shear --fix over every member'),
        }),
        'upgrade--cargo': {
            inputs: graph,
            metadata: { description: 'Moves every dependency requirement to its newest release, prereleases above a stable line included, with cargo upgrade, then the lock with cargo update', help: { command: 'cargo upgrade --help', example: { options: { dryRun: true } } } },
        },
        'clean--cargo': {
            options: { commands: [['cargo', 'clean']], cwd: workspace.root },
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

const inferProject = (workspace: Workspace, member: Option.Option<Member>, roots: readonly string[], stated: TargetConfiguration['inputs']) => {
    const crate = Option.map(member, (held) => {
        const { implicitDependencies = [], tags = [], targets = {} } = held.crate.metadata?.nx ?? {};
        return {
            name: String.kebabToSnake(held.crate.name),
            namedInputs: { default: crateInputs(workspace, held, stated) },
            implicitDependencies: [
                ...implicitDependencies,
                ...Array.intersection(
                    roots,
                    held.crate.dependencies.flatMap(({ path }) => Array.fromNullishOr(path)),
                ).map((root) => `directory:${escapeGlob(root)}`),
            ],
            ...(held.versioned && { release: { version: { versionActionsOptions: { workspace: posix.join(workspace.root, MANIFEST), lock: workspace.lock, ...Record.getSomes({ registry: held.registry }) } } } }),
            tags: ['technology:rust', ...tags],
            targets: Record.union({ ...crateTargets(workspace, held), ...(held.root === workspace.root && workspaceTargets(workspace)) }, targets, (row, own) => mergeTargetConfigurations(own, row)),
        };
    });
    return { metadata: { technologies: ['rust'] }, ...Option.getOrElse(crate, () => ({ targets: workspaceTargets(workspace) })) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { inferProject };
