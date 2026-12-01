import { posix } from 'node:path';
import { type CreateNodesContext, DependencyType, normalizePath, type ProjectConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs } from '@nx/devkit/internal';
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

const flag = (launcher: readonly string[], name: string) => Array.findFirst(launcher, (word) => (word.startsWith(name) ? Option.some(word.slice(name.length)) : Option.none()));

const preferred = <R extends Row>(held: readonly R[]) => [...held.filter(({ member }) => member.tested), ...held.filter(({ member }) => !member.tested)];

const edges = ({ configurations }: Entry) =>
    Array.dedupeWith(
        configurations.flatMap(({ members }) => members.flatMap(({ root, links }) => links.map(({ root: target, file }): RawProjectGraphDependency => (file === undefined ? { source: root, target, type: DependencyType.implicit } : { source: root, target, type: DependencyType.static, sourceFile: file })))),
        (left, right) => left.source === right.source && left.target === right.target,
    );

const varied = <R extends Row, A>(rows: readonly R[], each: (row: R) => A) => Option.map(Array.head(rows), (first) => ({ options: each(first), configurations: Record.fromIterableWith(rows, (row) => [row.configuration.name, each(row)] as const), defaultConfiguration: first.configuration.name }));

const memberProject = ({ tree, presets, configurations }: Entry, rows: Array.NonEmptyReadonlyArray<Row>, { outputPath }: Options, declared: Stated, versioned: boolean, context: CreateNodesContext, anchor: Anchor): Option.Option<ProjectConfiguration> => {
    const { name, root } = Array.headNonEmpty(rows).member;
    const contained = rows.filter(({ configuration }) => inside('.')(configuration.folder));
    const building = preferred(contained.filter(({ member }) => Array.isReadonlyArrayNonEmpty(member.targets) || Array.isReadonlyArrayNonEmpty(member.artifacts)));
    const built = (row: Row) => ({ tree, configure: row.configuration.configure, ...(row.configuration.build !== undefined && { build: row.configuration.build }), folder: row.configuration.folder, targets: row.member.targets });
    const run = (argv: readonly string[]) => ({ cwd: tree, command: line(argv) });
    const linted = building.filter(({ member, configuration }) => Array.isReadonlyArrayNonEmpty(member.targets) && Array.isReadonlyArrayNonEmpty(configuration.tidy));
    const roots = Array.dedupe(configurations.flatMap(({ members }) => members.map(Struct.get('root')))).filter((other) => other !== root && other !== tree);
    const owners = (manifest: string) =>
        Option.contains(
            Array.findFirst(
                Array.dedupe(configurations.flatMap(({ members }) => members.map(Struct.get('root')))).toSorted((left, right) => right.length - left.length),
                (held) => Option.liftPredicate(held, () => inside(held)(manifest)),
            ),
            root,
        );
    const manifests = Array.dedupe(configurations.flatMap(({ inputs }) => inputs.filter((file) => posix.basename(file) === REGISTRY.manifest && owners(file))));
    const typed = rows.filter(({ member, configuration }) => member.top && configuration.database);
    const packing = Array.dedupeWith(
        building.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset }))),
        (left, right) => left.preset === right.preset,
    );
    const archives = (row: Row) => (outputPath === undefined ? posix.join(row.member.directory, 'packages') : posix.join(outputPath, 'cpack'));
    const programs = Array.dedupe(linted.flatMap(({ configuration }) => configuration.tidy.map(({ launcher }) => launcher[0] ?? ''))).filter((program) => program !== '' && !posix.isAbsolute(program));
    const configs = Array.dedupe(
        linted.flatMap(({ configuration }) =>
            configuration.tidy.flatMap(({ launcher }) =>
                Option.match(flag(launcher, '--config-file='), {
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
                    metadata: { description: `Builds the targets of ${name} with cmake --build in the tree its configure preset writes, configuring the tree first where it holds no CMakeCache.txt`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } },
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
                metadata: { description: `Builds the targets of ${name} in the tree of a configure preset setting CMAKE_<LANG>_CLANG_TIDY, whose compiles run clang-tidy and report its findings`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } },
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
                                Array.findFirst(row.configuration.tidy, ({ launcher }) => flag(launcher, '--format-style=')),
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
                        description: `Configures a tree of its own under the build folder of a configure preset setting CMAKE_<LANG>_CLANG_TIDY, with clang-tidy findings as warnings and fixes exported through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, builds the targets of ${name} there, and applies the fixes with clang-apply-replacements --format`,
                        help: { command: 'clang-apply-replacements --help', example: { args: ['--ignore-insert-conflict'] } },
                    },
                }),
            ),
        }),
        test: Record.getSomes({
            ctest: Option.map(
                varied(tested, (row) => run(['ctest', '--preset', row.preset, '--test-dir', posix.relative(tree, row.member.directory)])),
                (row): TargetConfiguration => {
                    const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && Array.isReadonlyArrayNonEmpty(other.targets) && below(member.directory)(other.directory)).map(Struct.get('name'))));
                    return {
                        executor: 'nx:run-commands',
                        ...row,
                        cache: true,
                        dependsOn: [...(Array.isReadonlyArrayNonEmpty(building) ? ['build--cmake'] : []), ...(Array.isReadonlyArrayNonEmpty(covered) ? [{ projects: covered, target: 'build--cmake' }] : [])],
                        inputs: [...SOURCES, ...(Array.isReadonlyArrayNonEmpty(covered) ? [{ input: 'default', projects: covered }] : [])],
                        metadata: { description: `Runs the tests of the build folder of ${name} with ctest under the test preset of its workflow`, help: { command: 'ctest --help', example: { args: ['--output-on-failure'] } } },
                    };
                },
            ),
        }),
        install: Record.getSomes({
            cmake: Option.map(
                varied(
                    building.filter(({ member }) => member.install),
                    (row) => run(['cmake', '--install', posix.relative(tree, row.member.directory)]),
                ),
                (row): TargetConfiguration => ({
                    executor: 'nx:run-commands',
                    ...row,
                    dependsOn: ['build--cmake'],
                    inputs: SOURCES,
                    metadata: { description: `Installs the build of ${name} under the install prefix its configure preset states, or the --prefix a run passes, with cmake --install`, help: { command: 'cmake --install', example: { args: ['--prefix', 'stage'] } } },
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
                    metadata: { description: `Builds the targets of ${name}, empties its archive folder, and packs its install tree with cpack under the package preset, which names the archive`, help: { command: 'cpack --help', example: { args: ['--verbose'] } } },
                }),
            ),
        }),
        typegen: Record.getSomes({
            cmake: Option.map(
                varied(typed, (row) => run(['cmake', '--preset', row.configuration.configure])),
                (row): TargetConfiguration => ({
                    executor: 'nx:run-commands',
                    ...row,
                    parallelism: false,
                    inputs: SOURCES,
                    metadata: { description: 'Configures the tree of a configure preset with cmake --preset, which writes the compile_commands.json clangd and clang-tidy read', help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
                }),
            ),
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
    const files = Array.dedupe([...presets, ...rows.flatMap(({ configuration }) => configuration.inputs.filter((file) => !roots.some((other) => inside(other)(file)))), ...rows.flatMap(({ member }) => member.inputs)]).filter((file) => !inside(root)(file));
    return Option.liftPredicate(
        projected(root, 'cmake', tools, declared, anchor, {
            name,
            tags: [...(Array.isReadonlyArrayNonEmpty(building) ? ['technology:cmake'] : []), ...(released ? tagged(context.nxJsonConfiguration) : [])],
            ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
            namedInputs: { default: [...(getNamedInputs(root, context)['default'] ?? ['{projectRoot}/**/*']), ...files.map(templated('.')), { env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, PLATFORM] },
        }),
        () => Object.values(tools).some((held) => !Record.isEmptyRecord(held)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { edges, grouped, memberProject, Options };
