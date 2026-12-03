import { posix, resolve } from 'node:path';
import { type CreateNodesContext, DependencyType, normalizePath, type ProjectConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getNamedInputs } from '@nx/devkit/internal';
import { above, type Anchor, below, EXECUTORS, executors, inside, line, PLATFORM, projected, type Stated, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { Array, Option, Record, Schema, Struct } from 'effect';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };
import { type Configuration, type Entry, type Member, REGISTRY } from '#/workspace';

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

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({
        description: 'outputPath: workspace folder each project writes its CPack archives under as <outputPath>/cpack, {projectName} naming the project, absent writes archives under packages in the project build folder',
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const grouped = ({ configurations }: Entry) =>
    Record.values(
        Array.groupBy(
            configurations.flatMap((configuration) => configuration.members.map((member): Row => ({ configuration, member }))),
            ({ member }) => member.root,
        ),
    );

const flag = (launcher: readonly string[], name: string) => {
    const pattern = new RegExp(`^--?${RegExp.escape(name)}(?:=(?<value>.*))?$`, 'u');
    return Array.findFirst(launcher, (word, index) => Option.flatMapNullishOr(Option.fromUndefinedOr(pattern.exec(word)?.groups), ({ value }) => value ?? launcher[index + 1]));
};

const preferred = <R extends Row>(held: readonly R[]) => [...held.filter(({ member }) => member.tested), ...held.filter(({ member }) => !member.tested)];

const edges = ({ configurations }: Entry) =>
    Array.dedupeWith(
        configurations.flatMap(({ members }) => members.flatMap(({ root, links }) => links.map(({ root: target, file }): RawProjectGraphDependency => (file === undefined ? { source: root, target, type: DependencyType.implicit } : { source: root, target, type: DependencyType.static, sourceFile: file })))),
        (left, right) => left.source === right.source && left.target === right.target,
    );

const varied = <R extends Row, A>(rows: readonly R[], each: (row: R) => A) => Option.map(Array.head(rows), (first) => ({ options: each(first), configurations: Record.fromIterableWith(rows, (row) => [row.configuration.name, each(row)] as const), defaultConfiguration: first.configuration.name }));

const memberProject = (
    { tree, presets, planned, configurations }: Entry,
    { name, root }: { readonly name: string | undefined; readonly root: string },
    rows: readonly Row[],
    { outputPath }: Options,
    declared: Stated,
    versioned: boolean,
    context: CreateNodesContext,
    anchor: Anchor,
): Option.Option<ProjectConfiguration> => {
    const contained = rows.filter(({ configuration }) => inside('.')(configuration.folder));
    const building = preferred(contained.filter(({ member, configuration }) => Array.isReadonlyArrayEmpty(configuration.tidy) && (Array.isReadonlyArrayNonEmpty(member.targets) || Array.isReadonlyArrayNonEmpty(member.artifacts))));
    const configured = (row: Row) => ({ tree, configure: row.configuration.configure });
    const built = (row: Row) => ({ ...configured(row), ...(Array.isReadonlyArrayNonEmpty(row.member.targets) && { build: row.configuration.build === undefined ? {} : { preset: row.configuration.build } }) });
    const linted = preferred(contained.filter(({ member, configuration }) => Array.isReadonlyArrayNonEmpty(member.targets) && Array.isReadonlyArrayNonEmpty(configuration.tidy)));
    const roots = new Map([tree, ...configurations.flatMap(({ members }) => members.map(Struct.get('root')))].map((at) => [at, at] as const));
    const manifests = Array.dedupe(configurations.flatMap(({ manifest }) => Array.fromNullishOr(manifest))).filter((manifest) => findProjectForPath(manifest, roots) === root);
    const configures = root === tree ? Array.dedupe(planned.map(Struct.get('configure'))) : [];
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
                    onNone: () => [...above(posix.dirname(root)), posix.join(root, '**')].map((at) => posix.join(at, '.clang-tidy')),
                    onSome: (file) => Array.fromNullishOr(posix.isAbsolute(normalizePath(file)) ? normalizePath(posix.relative(normalizePath(context.workspaceRoot), normalizePath(file))) : undefined).filter(inside('.')),
                }),
            ),
        ),
    );
    const tested = preferred(contained.flatMap((row) => Array.fromNullishOr(row.member.tested ? row.configuration.test : undefined).map((preset) => ({ ...row, preset }))));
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
            'clang-tidy': Option.map(varied(linted, built), (row): TargetConfiguration => ({
                executor: CMAKE.cmake,
                ...row,
                cache: true,
                parallelism: false,
                inputs: [...SOURCES, ...configs.map(templated('.')), ...programs.map((program) => ({ runtime: line([program, '--version']) }))],
                metadata: { description: `Configures the tree of a configure preset setting CMAKE_<LANG>_CLANG_TIDY with cmake --preset, then builds the targets of ${name} there, whose compiles run clang-tidy and report its findings`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } },
            })),
        }),
        fix: Record.getSomes({
            'clang-tidy': Option.map(
                varied(linted, (row) => ({
                    ...built(row),
                    fixes: {
                        variables: row.configuration.tidy.map(Struct.get('variable')),
                        ...Option.getOrUndefined(
                            Option.map(
                                Array.findFirst(row.configuration.tidy, ({ launcher }) => flag(launcher, 'format-style')),
                                (style) => ({ style }),
                            ),
                        ),
                    },
                })),
                (row): TargetConfiguration => ({
                    executor: CMAKE.cmake,
                    ...row,
                    parallelism: false,
                    inputs: SOURCES,
                    metadata: {
                        description: `Configures the tree of a configure preset setting CMAKE_<LANG>_CLANG_TIDY with cmake --preset, then a tree of its own under its build folder, with clang-tidy findings as warnings and fixes exported through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, builds the targets of ${name} there, and applies the fixes with clang-apply-replacements --format`,
                        help: { command: 'clang-apply-replacements --help', example: { args: ['--ignore-insert-conflict'] } },
                    },
                }),
            ),
        }),
        test: Record.getSomes({
            ctest: Option.map(
                varied(tested, (row) => ({ ...configured(row), test: { preset: row.preset, directory: row.member.directory } })),
                (row): TargetConfiguration => {
                    const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && Array.isReadonlyArrayNonEmpty(other.targets) && below(member.directory)(other.directory)).map(Struct.get('name'))));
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
        typegen: Array.match(configures, {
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
    const released = versioned && Array.isReadonlyArrayNonEmpty(packing);
    const files = Array.dedupe([...presets, ...rows.flatMap(({ configuration }) => configuration.inputs.filter((file) => (findProjectForPath(file, roots) ?? tree) === tree)), ...rows.flatMap(({ member }) => member.inputs)]).filter((file) => !inside(root)(file));
    return Option.liftPredicate(
        projected(root, 'cmake', tools, declared, anchor, {
            ...(name !== undefined && { name }),
            tags: [...(Array.isReadonlyArrayNonEmpty(building) ? ['technology:cmake'] : []), ...(released ? tagged(context.nxJsonConfiguration) : [])],
            ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
            namedInputs: { default: [...(getNamedInputs(resolve(context.workspaceRoot, root), context)['default'] ?? ['{projectRoot}/**/*']), ...files.map(templated('.')), { env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, PLATFORM] },
        }),
        () => rows.some(({ member }) => member.hasAbstractTargets) || Object.values(tools).some((held) => !Record.isEmptyRecord(held)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { edges, grouped, memberProject, Options };
