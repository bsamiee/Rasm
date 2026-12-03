import { dirname, posix, relative } from 'node:path';
import { normalizePath, type ProjectConfiguration, type TargetConfiguration } from '@nx/devkit';
import { aggregated, type Anchor, executors, joined, templated, type Verbs } from '@rasm/nx/inference';
import { Array, Option, Record } from 'effect';
import collection from '#/executors.json' with { type: 'json' };
import type { Cargo, Command } from '#/executors/cargo/executor';
import plugin from '#/package.json' with { type: 'json' };
import { ACTIONS, MANIFEST, type Member, Target, type Workspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXECUTORS = executors(plugin.name, collection.executors);
const DENIED = [
    { tool: 'cargo-deny', checks: ['bans', 'licenses', 'sources'] },
    { tool: 'cargo-deny-advisories', checks: ['advisories'] },
] as const;
const LOCKED = '--locked';
const COMPILED = [LOCKED, '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const CARGO_INPUT = 'cargo';
const SOURCES: NonNullable<TargetConfiguration['inputs']> = [CARGO_INPUT, '^default', { externalDependencies: [] }];

// --- [OPERATIONS] ----------------------------------------------------------------------

const version = (tool: string) => ({ runtime: `cargo ${tool} --version` });

const suites = (run: Array.NonEmptyReadonlyArray<string>): Command => ({ args: Array.appendAll(run, [LOCKED, '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1']), env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1' } });

const cargoTarget = (help: string, description: string, options: Cargo, extra: Partial<TargetConfiguration>): TargetConfiguration => ({
    executor: EXECUTORS.cargo,
    options,
    inputs: SOURCES,
    metadata: { description, help: { command: `cargo ${help} --help`, example: { args: ['--verbose'] } } },
    ...extra,
});

const crateInputs = (workspace: Workspace, { crate, root }: Member, stated: TargetConfiguration['inputs']): NonNullable<ProjectConfiguration['namedInputs']> => {
    const folders = Array.dedupe(crate.targets.map(({ src_path }) => normalizePath(relative(dirname(crate.manifest_path), dirname(src_path)))));
    return {
        default: [CARGO_INPUT],
        [CARGO_INPUT]: [
            ...(stated ?? (folders.includes('') ? ['{projectRoot}/**/*'] : [posix.join('{projectRoot}', MANIFEST), ...[...folders.map((at) => posix.join(at, '**/*')), ...Array.fromNullishOr(crate.readme)].map((at) => templated('.')(posix.join(root, at)))])),
            templated('.')(workspace.lock),
            templated('.')(posix.join(workspace.root, MANIFEST)),
            ...workspace.unified,
            ...workspace.configs,
            { runtime: 'rustc -vV' },
            ...workspace.compiler.map((env) => ({ env })),
        ],
    };
};

const crateTargets = (workspace: Workspace, { crate, root, linted, strategies }: Member): Verbs => {
    const selected = { cwd: workspace.root, package: crate.name, unification: workspace.unification };
    const kinds = [...(crate.targets.some(Target.example) ? [...(crate.targets.some(Target.library) ? ['--lib'] : []), '--bins', '--tests', '--benches'] : ['--all-targets']), '--all-features'];
    const plain = Option.isNone(workspace.nextest);
    const tested = crate.targets.some(({ test }) => test);
    const documented = crate.targets.some(({ doctest }) => doctest);
    const products = crate.targets.filter(Target.own).flatMap(workspace.uplifted);
    const outputs = (profile: string) => Option.toArray(workspace.placed).flatMap((artifacts) => products.map(({ folder, file }) => templated('.')(posix.join(artifacts, ...folder, profile, file))));
    const debug = outputs('debug');
    const profiles = ['release', ...workspace.profiles];
    const built = (profile: readonly string[]): Array.NonEmptyReadonlyArray<Command> => [{ args: ['build', ...profile, ...COMPILED] }];
    const installed = (profile: readonly string[]): Array.NonEmptyReadonlyArray<Command> => [{ args: Array.prependAll(['install', '--path', posix.relative(workspace.root, root) || '.', ...profile, ...COMPILED], workspace.toolchain) }];
    const checked = (placed: (selection: readonly string[]) => Command) => Array.map(Array.prepend(strategies.map(Option.some), Option.none()), (profile) => placed([...kinds, ...Option.toArray(profile).flatMap((name) => ['--profile', name]), ...COMPILED]));
    const libtest = (run: Array.NonEmptyReadonlyArray<string>): Command => ({ args: Array.appendAll(run, [...(plain ? [] : ['--doc']), LOCKED]) });
    const linting: Verbs =
        workspace.libraries.length > 0
            ? {
                  check: {
                      dylint: cargoTarget(
                          'dylint',
                          `Reports the Dylint findings of ${crate.name} with cargo dylint`,
                          { ...selected, commands: checked((selection) => ({ args: ['dylint', '--all', '--fail-on-no-libraries'], trailing: selection })) },
                          { cache: true, inputs: [...SOURCES, ...workspace.libraries, { env: 'DYLINT_RUSTFLAGS' }, version('dylint')] },
                      ),
                  },
                  fix: { dylint: cargoTarget('dylint', `Applies the Dylint suggestions for ${crate.name} with cargo dylint --fix`, { ...selected, commands: [{ args: ['dylint', '--all', '--fail-on-no-libraries', '--fix'], trailing: ['--allow-dirty', ...kinds, ...COMPILED] }] }, {}) },
              }
            : {};
    return joined(linting, {
        build: {
            ...(crate.targets.some(Target.own) && {
                cargo: cargoTarget(
                    'build',
                    `Builds ${crate.name} with cargo build from the committed Cargo.lock`,
                    { ...selected, commands: built([]), outputs: debug },
                    {
                        ...(Option.isSome(workspace.placed) && { cache: true }),
                        outputs: debug.map((_, index) => `{options.outputs.${index}}`),
                        configurations: Record.fromIterableWith(profiles, (profile) => [profile, { commands: built(['--profile', profile]), outputs: outputs(profile) }] as const),
                    },
                ),
            }),
        },
        test: {
            ...(!plain &&
                tested && {
                    nextest: {
                        ...cargoTarget('nextest run', `Tests ${crate.name} with cargo nextest run`, { ...selected, commands: [suites(['nextest', 'run'])] }, { cache: true, inputs: [...SOURCES, ...Option.toArray(workspace.nextest).map(templated('.')), { env: 'NEXTEST_PROFILE' }, version('nextest')] }),
                        executor: EXECUTORS.nextest,
                    },
                }),
            ...((plain ? tested || documented : documented) && {
                cargo: cargoTarget('test', plain ? `Tests ${crate.name} with cargo test` : `Runs the documentation tests of ${crate.name} with cargo test --doc`, { ...selected, commands: [libtest(['test'])] }, { cache: true }),
            }),
        },
        check: {
            rustdoc: cargoTarget('doc', `Reports the rustdoc lint findings of ${crate.name} under every feature with cargo doc --no-deps --all-features`, { ...selected, commands: [{ args: ['doc', '--no-deps', '--all-features', ...COMPILED] }] }, { cache: true }),
            clippy: cargoTarget('clippy', `Reports the clippy findings of ${crate.name} with cargo clippy`, { ...selected, commands: checked((selection) => ({ args: ['clippy', ...selection] })) }, { cache: true, inputs: [...SOURCES, ...linted, { env: 'CLIPPY_CONF_DIR' }] }),
        },
        fix: {
            clippy: cargoTarget('clippy --fix', `Applies the clippy suggestions for ${crate.name} with cargo clippy --fix`, { ...selected, commands: [{ args: ['clippy', '--fix', '--allow-dirty', ...kinds, ...COMPILED] }] }, {}),
        },
        install: {
            ...(crate.targets.some(Target.binary) &&
                !crate.targets.some(Target.suite) && {
                    cargo: cargoTarget(
                        'install',
                        `Installs the binaries of ${crate.name} into Cargo's install root with cargo install --path, building in the workspace target folder, in release unless a configuration names a profile`,
                        { cwd: workspace.root, unification: workspace.unification, commands: installed([]) },
                        Array.match(workspace.profiles, { onEmpty: () => ({}), onNonEmpty: (named) => ({ configurations: Record.fromIterableWith(named, (profile) => [profile, { commands: installed(['--profile', profile]) }] as const) }) }),
                    ),
                }),
        },
    });
};

const workspaceTargets = (workspace: Workspace): Verbs => {
    const graph = [...[...Array.dedupe([...workspace.members.map((member) => member.manifest), posix.join(workspace.root, MANIFEST)]), workspace.lock].map(templated('.')), ...workspace.configs];
    const check = Record.fromIterableWith(
        workspace.deny.flatMap(({ files, tables }) => DENIED.map((row) => ({ ...row, files, selected: Array.intersection(row.checks, tables) }))).filter(({ selected }) => selected.length > 0),
        ({ tool, files, selected }): readonly [string, TargetConfiguration] => [
            tool,
            {
                cache: true,
                executor: 'nx:run-commands',
                options: { cwd: workspace.root, command: ['cargo', 'deny', LOCKED, '--workspace', 'check', '--deny', 'warnings', ...selected].join(' ') },
                inputs: [...graph, ...files.map(templated('.')), version('deny'), { externalDependencies: [] }],
                metadata: { description: `Reports the cargo-deny ${selected.join(', ')} findings of the workspace graph with cargo deny check, failing on any warning, outside the Cargo batch as it reads the whole graph once`, help: { command: 'cargo deny check --help', example: { args: ['--show-stats'] } } },
            },
        ],
    );
    const sheared = Array.match(workspace.sheared ? workspace.members : [], {
        onEmpty: () => ({ check: {}, fix: {} }),
        onNonEmpty: (members) => {
            const shear = ['cargo', 'shear', LOCKED, '--deny-warnings', ...members.flatMap(({ crate }) => ['--package', crate.name])];
            const help = { command: 'cargo shear --help', example: { args: ['--expand'] } };
            const read = [...graph, ...members.map(({ root }) => templated('.')(posix.join(root, '**/*.rs'))), version('shear'), { externalDependencies: [] }];
            return {
                check: {
                    'cargo-shear': {
                        cache: true,
                        executor: 'nx:run-commands',
                        options: { cwd: workspace.root, command: shear.join(' ') },
                        inputs: read,
                        metadata: { description: 'Reports the dependencies no source of a workspace member names and the source files no module tree links, with cargo shear over every member, failing on any warning', help },
                    },
                },
                fix: { 'cargo-shear': { executor: 'nx:run-commands', options: { cwd: workspace.root, command: [...shear, '--fix'].join(' ') }, inputs: read, metadata: { description: 'Removes the dependencies no source of a workspace member names with cargo shear --fix over every member', help } } },
            };
        },
    });
    return {
        check: { ...check, ...sheared.check },
        fix: sheared.fix,
        upgrade: {
            cargo: {
                executor: EXECUTORS.upgrade,
                inputs: [...graph, { externalDependencies: [] }],
                options: { cwd: workspace.root },
                metadata: { description: 'Moves every dependency requirement to its newest release, prereleases above a stable line included, with cargo upgrade, then the lock with cargo update', help: { command: 'cargo upgrade --help', example: { options: { dryRun: true } } } },
            },
        },
    };
};

const projectTargets = (workspace: Workspace, member: Option.Option<Member>, stated: Readonly<Record<string, Pick<TargetConfiguration, 'inputs'>>>, anchor: Anchor, published: Readonly<Record<string, TargetConfiguration>>): Record<string, TargetConfiguration> => {
    const nested = Option.filter(member, ({ root }) => root !== workspace.root);
    const shipped = Option.filter(member, ({ versioned, packable }) => versioned && packable);
    const packed = Option.zipWith(shipped, workspace.placed, ({ crate, packages }, artifacts) =>
        cargoTarget(
            'package',
            `Packs ${crate.name} into a .crate archive with cargo package beside the workspace crates it depends on, without the verification build`,
            { cwd: workspace.root, package: crate.name, unification: workspace.unification, commands: [{ args: ['package', '--no-verify', LOCKED], packages }] },
            { cache: true, outputs: [templated('.')(posix.join(artifacts, 'package', `${crate.name}-${crate.version}.crate`))] },
        ),
    );
    const tools = [...Option.toArray(Option.map(member, (held) => crateTargets(workspace, held))), ...(Option.isNone(nested) ? [workspaceTargets(workspace)] : []), { pack: Record.getSomes({ cargo: packed }) }].reduce(joined);
    const cleaned = Option.match(nested, {
        onNone: () => {
            const [collected, linted] = [workspace.unstable.includes('gc'), workspace.libraries.length > 0];
            return {
                commands: [['cargo', 'clean']] as const,
                configurations: { cache: { commands: [['cargo', 'clean'], ...(collected ? [['cargo', 'clean', 'gc', '--max-download-age=0 seconds']] : [])], folders: linted ? [{ variable: 'DYLINT_DRIVER_PATH', home: ['.dylint_drivers'] }] : [] } },
                description: [
                    'Removes the build folder of the workspace with cargo clean',
                    ...(collected ? ['under configuration cache deletes every registry and git download under $CARGO_HOME with cargo clean gc --max-download-age="0 seconds"'] : []),
                    ...(linted ? ['under configuration cache empties the Dylint drivers folder DYLINT_DRIVER_PATH names, ~/.dylint_drivers where it is unset'] : []),
                ].join(', and '),
            };
        },
        onSome: ({ crate }) => {
            const profiles = ['dev', 'release', ...workspace.profiles];
            return { commands: profiles.map((profile) => ['cargo', 'clean', '--package', crate.name, '--profile', profile, LOCKED] as const), configurations: {}, description: `Removes the build artifacts of ${crate.name} in profiles ${profiles.join(', ')} with cargo clean --profile` };
        },
    });
    return aggregated(
        {
            ...tools,
            attach: Record.getSomes({ gh: Option.as(packed, { dependsOn: ['pack--cargo'] }) }),
            clean: {
                cargo: {
                    options: { commands: cleaned.commands, cwd: workspace.root },
                    configurations: cleaned.configurations,
                    parallelism: false,
                    metadata: { description: cleaned.description, help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } } },
                },
            },
        },
        stated,
        'rust',
        anchor,
        published,
    );
};

const released = ({ crate, versioned, packages }: Member, { root: cwd, lock }: Workspace) => {
    const [registry, ...others] = crate.publish ?? [];
    const named = registry === undefined || others.length > 0 || registry === 'crates-io' ? {} : { registry };
    const published: Record<string, TargetConfiguration> =
        crate.publish?.length === 0
            ? {}
            : {
                  'nx-release-publish': {
                      executor: EXECUTORS['release-publish'],
                      options: { cwd, package: crate.name, packages, ...named },
                      dependsOn: ['^nx-release-publish'],
                      inputs: SOURCES,
                      metadata: { technologies: ['rust'], description: `Publishes ${crate.name} with cargo publish at the version nx release tagged at the checked-out commit, skipping a version the sparse index of its registry lists`, help: { command: 'cargo publish --help', example: { options: { dryRun: true } } } },
                  },
              };
    return versioned ? { tags: ['release'], release: { version: { versionActions: ACTIONS, versionActionsOptions: { workspace: posix.join(cwd, MANIFEST), lock, ...named } } }, targets: published } : { targets: {} };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { crateInputs, projectTargets, released };
