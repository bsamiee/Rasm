import { posix, resolve } from 'node:path';
import { type CreateNodesContext, DependencyType, normalizePath, type ProjectConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/files';
import { type Anchor, EXECUTORS, executors, PLATFORM, projected, type Stated, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { line } from '@rasm/nx/runtime';
import { Array, Option, Record, Schema, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };
import { type Configuration, type Entry, flag, type Member, REGISTRY } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

interface Row {
    readonly configuration: Configuration;
    readonly member: Member;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CMAKE = executors(plugin.name, collection.executors);
const SOURCES: NonNullable<TargetConfiguration['inputs']> = ['default', '^default', { externalDependencies: [] }];
const REGISTRIES = new Set<string>(Record.values(REGISTRY));

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const grouped = ({ configurations }: Entry) =>
    Record.values(
        Array.groupBy(
            configurations.flatMap((configuration) => configuration.members.map((member): Row => ({ configuration, member }))),
            ({ member }) => member.root,
        ),
    );

const preferred = <R extends Row>(held: readonly R[]) => [...held.filter(({ member }) => member.tested), ...held.filter(({ member }) => !member.tested)];

const edges = ({ configurations }: Entry) =>
    Array.dedupeWith(
        configurations.flatMap(({ members }) => members.flatMap(({ root, links }) => links.map(({ root: target, file }): RawProjectGraphDependency => (file === undefined ? { source: root, target, type: DependencyType.implicit } : { source: root, target, type: DependencyType.static, sourceFile: file })))),
        (left, right) => left.source === right.source && left.target === right.target,
    );

const varied = <R extends Row, A>(rows: readonly R[], each: (row: R) => A) => Option.map(Array.head(rows), (first) => ({ options: each(first), configurations: Record.fromIterableWith(rows, (row) => [row.configuration.name, each(row)] as const), defaultConfiguration: first.configuration.name }));

const lintPresets = ({ configure, build }: Configuration) => ({ configure, ...(build !== undefined && { build }) });

const tasked = ({ configurations }: Entry, root: string, rows: readonly Row[]) => {
    const contained = rows.filter(({ configuration }) => inside('.')(configuration.folder));
    return {
        building: preferred(contained.filter(({ member, configuration }) => Array.isReadonlyArrayEmpty(configuration.tidy) && (Array.isReadonlyArrayNonEmpty(member.targets) || Array.isReadonlyArrayNonEmpty(member.artifacts)))),
        linted: contained.filter(({ member, configuration }) => configuration.tidy.some(({ language }) => member.languages.includes(language))),
        tested: contained.flatMap((row) => Array.fromNullishOr(row.member.tested ? row.configuration.test : undefined).map((preset) => ({ ...row, preset }))),
        manifests: Array.dedupe(configurations.flatMap(({ manifest, owner }) => Array.fromNullishOr(owner === root ? manifest : undefined))),
    };
};

const listed = (entry: Entry) =>
    grouped(entry)
        .filter((rows) => rows.some(({ member }) => member.hasAbstractTargets) || Object.values(tasked(entry, Array.headNonEmpty(rows).member.root, rows)).some(Array.isReadonlyArrayNonEmpty<unknown>))
        .map((rows) => Array.headNonEmpty(rows).member.root);

const memberProject = (entry: Entry, { name, root }: { readonly name: string | undefined; readonly root: string }, rows: readonly Row[], { outputPath }: Options, declared: Stated, context: CreateNodesContext, anchor: Anchor): Option.Option<ProjectConfiguration> => {
    const { tree, presets, planned, configures, configurations } = entry;
    const { building, linted, tested, manifests } = tasked(entry, root, rows);
    const configured = (row: Row) => ({ tree, configure: row.configuration.configure });
    const built = (row: Row) => ({ ...configured(row), ...(Array.isReadonlyArrayNonEmpty(row.member.targets) && { build: row.configuration.build === undefined ? {} : { preset: row.configuration.build } }) });
    const packing = Array.dedupeWith(
        building.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset }))),
        (left, right) => left.preset === right.preset,
    );
    const archives = (row: Row) => (outputPath === undefined ? posix.join(row.member.directory, 'packages') : posix.join(outputPath, 'cpack'));
    const programs = Array.dedupe(linted.flatMap(({ configuration }) => configuration.tidy.flatMap(({ launcher }) => Array.fromNullishOr(launcher[0])))).filter((program) => program !== '' && !posix.isAbsolute(program));
    const configs = Array.dedupe(
        linted.flatMap(({ configuration }) =>
            configuration.tidy.flatMap(({ launcher }) =>
                Option.match(flag(launcher, 'config-file'), {
                    onNone: () => [...ancestorDirectories(root), posix.join(root, '**')].map((at) => posix.join(at, '.clang-tidy')),
                    onSome: (file) => Array.fromNullishOr(posix.isAbsolute(normalizePath(file)) ? normalizePath(posix.relative(normalizePath(context.workspaceRoot), normalizePath(file))) : undefined).filter(inside('.')),
                }),
            ),
        ),
    );
    const tidied = Option.map(Option.liftPredicate(linted, Array.isArrayNonEmpty), (held) => ({
        options: { tree, presets: held.map(({ configuration }) => lintPresets(configuration)) },
        configurations: Record.fromIterableWith(held, ({ configuration }) => [configuration.name, { presets: [lintPresets(configuration)] }] as const),
    }));
    const configuring = root === tree ? configures : [];
    const tools: Verbs = {
        build: Record.getSomes({
            cmake: Option.map(
                varied(building, (row) => ({ ...built(row), outputs: row.member.artifacts.map(templated('.')) })),
                (row): TargetConfiguration => ({
                    executor: CMAKE.cmake,
                    ...row,
                    outputs: Array.makeBy(Math.max(0, ...building.map(({ member }) => member.artifacts.length)), (index) => `{options.outputs.${index}}`),
                    cache: true,
                    parallelism: false,
                    inputs: SOURCES,
                    metadata: building.some(({ member }) => Array.isReadonlyArrayNonEmpty(member.targets))
                        ? { description: `Configures the tree of its configure preset with cmake --preset, then builds the targets of ${name} there with cmake --build`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } }
                        : { description: `Configures the tree of its configure preset with cmake --preset, whose vcpkg install builds port ${name} and installs the files vcpkg lists for it`, help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
                }),
            ),
        }),
        check: Record.getSomes({
            cmake: Option.map(Option.liftPredicate(configuring, Array.isReadonlyArrayNonEmpty), (held): TargetConfiguration => ({
                executor: CMAKE.configure,
                options: { tree, presets: held, graphed: true },
                parallelism: false,
                inputs: [...Array.dedupe([...presets, ...configurations.flatMap(({ inputs, globs }) => [...inputs, ...globs])]).map(templated('.')), { externalDependencies: [] }],
                metadata: { description: 'Configures the tree of each available configure preset in turn with cmake --preset, and fails where one lists a project the graph of the run lacks, as the run selected none of its tasks', help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
            })),
            'clang-tidy': Option.map(tidied, (varying): TargetConfiguration => ({
                executor: CMAKE['clang-tidy'],
                ...varying,
                cache: true,
                parallelism: false,
                inputs: [...SOURCES, ...configs.map(templated('.')), ...programs.map((program) => ({ runtime: line([program, '--version']) }))],
                metadata: {
                    description: `Configures the tree of each configure preset setting CMAKE_<LANG>_CLANG_TIDY in turn with cmake --preset, or of the one a configuration names, then builds the targets of ${name} there, whose compiles run clang-tidy and report its findings`,
                    help: { command: 'cmake --build', example: { args: ['--verbose'] } },
                },
            })),
        }),
        fix: Record.getSomes({
            'clang-tidy': Option.map(tidied, ({ options, configurations: varying }): TargetConfiguration => ({
                executor: CMAKE['clang-tidy'],
                options: { ...options, fixes: true },
                configurations: varying,
                parallelism: false,
                inputs: SOURCES,
                metadata: {
                    description: `Configures the tree of each configure preset setting CMAKE_<LANG>_CLANG_TIDY in turn with cmake --preset, or of the one a configuration names, then a tree of its own under its build folder, with clang-tidy findings as warnings and fixes exported through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, builds the targets of ${name} there, and applies the fixes with clang-apply-replacements --format`,
                    help: { command: 'clang-apply-replacements --help', example: { args: ['--ignore-insert-conflict'] } },
                },
            })),
        }),
        test: Record.getSomes({
            ctest: Option.map(
                varied(tested, (row) => ({ ...configured(row), test: { preset: row.preset, directory: row.member.directory } })),
                (row): TargetConfiguration => {
                    const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && Array.isReadonlyArrayNonEmpty(other.targets) && other.directory !== member.directory && inside(member.directory)(other.directory)).map(Struct.get('name'))));
                    return {
                        executor: CMAKE.cmake,
                        ...row,
                        cache: true,
                        parallelism: false,
                        dependsOn: [...(Array.isReadonlyArrayNonEmpty(building) ? ['build--cmake'] : []), ...(Array.isReadonlyArrayNonEmpty(covered) ? [{ projects: covered, target: 'build--cmake' }] : [])],
                        inputs: [...SOURCES, ...(Array.isReadonlyArrayNonEmpty(covered) ? [{ input: 'default', projects: covered }] : [])],
                        metadata: { description: `Configures the tree of its configure preset with cmake --preset, then runs the tests of the build folder of ${name} with ctest under the test preset of its workflow`, help: { command: 'ctest --help', example: { args: ['--output-on-failure'] } } },
                    };
                },
            ),
        }),
        install: Record.getSomes({
            cmake: Option.map(
                varied(
                    building.filter(({ member }) => member.install),
                    (row) => ({ ...configured(row), install: { directory: row.member.directory } }),
                ),
                (row): TargetConfiguration => ({
                    executor: CMAKE.cmake,
                    ...row,
                    parallelism: false,
                    dependsOn: ['build--cmake'],
                    inputs: SOURCES,
                    metadata: {
                        description: `Configures the tree of its configure preset with cmake --preset, then installs the build of ${name} under the install prefix that preset states, or the --prefix a run passes, with cmake --install`,
                        help: { command: 'cmake --install', example: { args: ['--prefix', 'stage'] } },
                    },
                }),
            ),
        }),
        pack: Record.getSomes({
            cpack: Option.map(
                varied(packing, (row) => ({ ...built(row), package: { preset: row.preset, config: posix.join(row.member.directory, 'CPackConfig.cmake'), archives: archives(row) } })),
                (row): TargetConfiguration => ({
                    executor: CMAKE.cmake,
                    ...row,
                    cache: true,
                    parallelism: false,
                    outputs: ['{options.package.archives}'],
                    inputs: SOURCES,
                    metadata: {
                        description: `Empties the archive folder of ${name}, configures the tree of its configure preset with cmake --preset, builds its targets, and packs its install tree with cpack under the package preset, which names the archive`,
                        help: { command: 'cpack --help', example: { args: ['--verbose'] } },
                    },
                }),
            ),
        }),
        typegen: Array.match(configuring, {
            onEmpty: () => ({}),
            onNonEmpty: (held) => ({
                cmake: {
                    executor: CMAKE.configure,
                    options: { tree, presets: held },
                    configurations: Record.fromIterableWith(planned, (plan) => [plan.name, { presets: [plan.configure] }] as const),
                    parallelism: false,
                    inputs: SOURCES,
                    metadata: {
                        description:
                            'Configures the tree of each available configure preset in turn with cmake --preset, or of the one a configuration names, which installs the packages the preset states, writes the compile_commands.json clangd and clang-tidy read, and records the tree whose File API reply the graph reads',
                        help: { command: 'cmake --help', example: { args: ['--fresh'] } },
                    },
                },
            }),
        }),
        upgrade: Array.match(manifests, {
            onEmpty: () => ({}),
            onNonEmpty: (held) => ({
                vcpkg: {
                    executor: EXECUTORS.upgrade,
                    options: { cwd: root, commands: held.map((manifest) => ['vcpkg', 'x-update-baseline', `--x-manifest-root=${posix.relative(root, posix.dirname(manifest)) || '.'}`] as const).map((apply) => ({ apply, preview: [...apply, '--dry-run', '--quiet'] })) },
                    inputs: [...Array.dedupe(held.flatMap((manifest) => configurations.flatMap(({ inputs }) => inputs.filter((file) => posix.dirname(file) === posix.dirname(manifest) && REGISTRIES.has(posix.basename(file)))))).map(templated('.')), { externalDependencies: [] }],
                    metadata: { description: `Moves the baselines of ${held.join(', ')} to the newest commit of each registry with vcpkg x-update-baseline`, help: { command: 'vcpkg help x-update-baseline', example: { options: { dryRun: true } } } },
                },
            }),
        }),
        attach: Record.getSomes({ gh: Option.as(Array.head(packing), { dependsOn: ['pack--cpack'] }) }),
    };
    const released = packing.some(({ member }) => member.versioned);
    const files = Array.dedupe([...presets, ...rows.flatMap(({ configuration }) => configuration.shared), ...rows.flatMap(({ member }) => member.inputs)]).filter((file) => !inside(root)(file));
    return Option.liftPredicate(
        projected(root, 'cmake', tools, declared, anchor, {
            ...(name !== undefined && { name }),
            tags: [...(Array.isReadonlyArrayNonEmpty([...building, ...linted]) ? ['technology:cmake'] : []), ...(released ? tagged(context.nxJsonConfiguration) : [])],
            ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
            namedInputs: { default: [...(getNamedInputs(resolve(context.workspaceRoot, root), context)['default'] ?? ['{projectRoot}/**/*']), ...files.map(templated('.')), { env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, PLATFORM] },
        }),
        () => rows.some(({ member }) => member.hasAbstractTargets) || Object.values(tools).some((held) => !Record.isEmptyRecord(held)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { edges, grouped, listed, memberProject, Options };
