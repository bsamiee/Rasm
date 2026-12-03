import { posix, resolve } from 'node:path';
import { type CreateNodesContext, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getNamedInputs } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/files';
import { type Anchor, EXECUTORS, executors, PLATFORM, projected, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { line } from '@rasm/nx/runtime';
import { Array, Option, Record, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };
import type { Entry } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CMAKE = executors(plugin.name, collection.executors);
const SOURCES: NonNullable<TargetConfiguration['inputs']> = ['default', '^default', { externalDependencies: [] }];

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, at: string) => posix.relative(base, at) || '.';

const vary = <R extends { readonly configuration: { readonly name: string } }>(tool: string, rows: readonly R[], options: (row: R) => object, target: TargetConfiguration): Readonly<Record<string, TargetConfiguration>> =>
    Array.match(rows, {
        onEmpty: () => ({}),
        onNonEmpty: (held) => ({
            [tool]: { executor: CMAKE.cmake, options: options(held[0]), configurations: Record.fromIterableWith(held, (row) => [row.configuration.name, options(row)] as const), defaultConfiguration: held[0].configuration.name, parallelism: false, inputs: SOURCES, ...target },
        }),
    });

const inferProjects = ({ tree, name: top, presets, planned, configures, readings }: Entry, outputPath: string | undefined, context: CreateNodesContext, anchor: Anchor) => {
    const configurations = planned.flatMap((plan) => readings.filter(({ preset }) => preset === plan.configure).map((reading) => ({ ...reading, ...plan, lint: { configure: plan.configure, build: plan.build === undefined ? [locate(tree, reading.folder)] : ['--preset', plan.build] } })));
    const roots = new Map([tree, ...configurations.flatMap(({ members }) => members.map(Struct.get('root')))].map((root) => [root, root] as const));
    const projects = Record.fromIterableWith(roots.keys(), (root) => {
        const rows = configurations.flatMap((configuration) =>
            configuration.members.filter((member) => member.root === root).map((member) => ({ configuration, member, test: member.tested ? configuration.test : undefined, built: { tree, configure: configuration.configure, ...(member.targets.length > 0 && { build: configuration.lint.build }) } })),
        );
        const name = rows[0]?.member.name ?? top;
        const contained = rows.filter(({ configuration }) => inside('.')(configuration.folder));
        const building = contained.filter(({ member, configuration }) => configuration.tidy.length === 0 && member.targets.length + member.artifacts.length > 0).toSorted((left, right) => Number(right.test !== undefined) - Number(left.test !== undefined));
        const linted = contained.filter(({ member, configuration }) => configuration.tidy.some(({ language }) => member.languages.includes(language)));
        const tested = contained.flatMap((row) => Array.fromNullishOr(row.test).map((preset) => ({ ...row, preset })));
        const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && other.targets.length > 0 && other.directory !== member.directory && inside(member.directory)(other.directory)).map(Struct.get('name'))));
        const packing = Array.dedupeWith(
            building.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset }))),
            (left, right) => left.preset === right.preset,
        );
        const manifests = Array.dedupe(configurations.flatMap(({ manifest }) => Array.fromNullishOr(manifest)).filter((manifest) => findProjectForPath(manifest, roots) === root));
        const registries = Array.dedupe(configurations.flatMap(({ inputs }) => inputs)).filter((file) => ['vcpkg.json', 'vcpkg-configuration.json'].includes(posix.basename(file)) && manifests.map(posix.dirname).includes(posix.dirname(file)));
        const launched = linted.flatMap(({ configuration }) => configuration.tidy);
        const programs = Array.dedupe(launched.flatMap(({ launcher }) => Array.take(launcher, 1))).filter((program) => !posix.isAbsolute(program));
        const configs = launched.flatMap(({ config }) =>
            config === undefined
                ? [...ancestorDirectories(root), posix.join(root, '**')].map((at) => posix.join(at, '.clang-tidy'))
                : [normalizePath(config)]
                      .filter(posix.isAbsolute)
                      .map((file) => posix.relative(normalizePath(context.workspaceRoot), file))
                      .filter(inside('.')),
        );
        const configuring = root === tree && configures.length > 0;
        const linting = { executor: CMAKE['clang-tidy'], configurations: Record.fromIterableWith(linted, ({ configuration }) => [configuration.name, { presets: [configuration.lint] }] as const), parallelism: false, inputs: SOURCES };
        const linters = { tree, presets: linted.map(({ configuration }) => configuration.lint) };
        const tools: Verbs = {
            build: vary('cmake', building, ({ built, member }) => ({ ...built, outputs: member.artifacts.map(templated('.')) }), {
                outputs: Array.makeBy(Math.max(0, ...building.map(({ member }) => member.artifacts.length)), (index) => `{options.outputs.${index}}`),
                cache: true,
                metadata: building.some(({ member }) => member.targets.length > 0)
                    ? { description: `Configures the tree of its configure preset with cmake --preset, then builds the targets of ${name} there with cmake --build`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } }
                    : { description: `Configures the tree of its configure preset with cmake --preset, whose vcpkg install builds port ${name} and installs the files vcpkg lists for it`, help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
            }),
            check: {
                ...(configuring && {
                    cmake: {
                        executor: CMAKE.configure,
                        options: { tree, presets: configures, graphed: true },
                        parallelism: false,
                        inputs: [...Array.dedupe([...presets, ...configurations.flatMap(({ inputs, globs }) => [...inputs, ...globs])]).map(templated('.')), { externalDependencies: [] }],
                        metadata: { description: 'Configures the tree of each available configure preset at once with cmake --preset, and fails where one lists a project the graph of the run lacks, as the run selected none of its tasks', help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
                    },
                }),
                ...(linted.length > 0 && {
                    'clang-tidy': {
                        ...linting,
                        options: linters,
                        cache: true,
                        inputs: [...SOURCES, ...Array.dedupe(configs).map(templated('.')), ...programs.map((program) => ({ runtime: line([program, '--version']) }))],
                        metadata: {
                            description: `Configures the tree of each configure preset setting CMAKE_<LANG>_CLANG_TIDY in turn with cmake --preset, or of the one a configuration names, then builds the targets of ${name} there, whose compiles run clang-tidy and report its findings`,
                            help: { command: 'cmake --build', example: { args: ['--verbose'] } },
                        },
                    },
                }),
            },
            fix: {
                ...(linted.length > 0 && {
                    'clang-tidy': {
                        ...linting,
                        options: { ...linters, fixes: true },
                        metadata: {
                            description: `Configures the tree of each configure preset setting CMAKE_<LANG>_CLANG_TIDY in turn with cmake --preset, or of the one a configuration names, then a tree of its own under its build folder, with clang-tidy findings as warnings and fixes exported through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, builds the targets of ${name} there, and applies the fixes with clang-apply-replacements --format`,
                            help: { command: 'clang-apply-replacements --help', example: { args: ['--ignore-insert-conflict'] } },
                        },
                    },
                }),
            },
            test: vary('ctest', tested, ({ preset, member, configuration: { configure } }) => ({ tree, configure, commands: [['ctest', '--preset', preset, '--test-dir', locate(tree, member.directory)]] }), {
                cache: true,
                dependsOn: [...(building.length > 0 ? ['build--cmake'] : []), ...(covered.length > 0 ? [{ projects: covered, target: 'build--cmake' }] : [])],
                inputs: [...SOURCES, ...(covered.length > 0 ? [{ input: 'default', projects: covered }] : [])],
                metadata: { description: `Configures the tree of its configure preset with cmake --preset, then runs the tests of the build folder of ${name} with ctest under the test preset of its workflow`, help: { command: 'ctest --help', example: { args: ['--output-on-failure'] } } },
            }),
            install: vary(
                'cmake',
                building.filter(({ member }) => member.install),
                ({ member, configuration: { configure } }) => ({ tree, configure, commands: [['cmake', '--install', locate(tree, member.directory)]] }),
                {
                    dependsOn: ['build--cmake'],
                    metadata: {
                        description: `Configures the tree of its configure preset with cmake --preset, then installs the build of ${name} under the install prefix that preset states, or the --prefix a run passes, with cmake --install`,
                        help: { command: 'cmake --install', example: { args: ['--prefix', 'stage'] } },
                    },
                },
            ),
            pack: vary(
                'cpack',
                packing,
                ({ preset, built, member: { directory }, configuration: { folder } }) => {
                    const archives = outputPath === undefined ? posix.join(directory, 'packages') : posix.join(outputPath, 'cpack');
                    const packed = ['cpack', '--preset', preset, '--config', locate(folder, posix.join(directory, 'CPackConfig.cmake')), '-B', locate(folder, directory), '-D', `CPACK_OUTPUT_FILE_PREFIX=${locate(folder, archives)}`];
                    return { ...built, commands: [['cmake', '-E', 'rm', '-rf', locate(tree, archives)], packed], outputs: [archives] };
                },
                {
                    cache: true,
                    outputs: ['{options.outputs.0}'],
                    metadata: {
                        description: `Configures the tree of its configure preset with cmake --preset, builds the targets of ${name}, and packs its install tree with cpack under the package preset, which names the archive, into an emptied folder`,
                        help: { command: 'cpack --help', example: { args: ['--verbose'] } },
                    },
                },
            ),
            typegen: {
                ...(configuring && {
                    cmake: {
                        executor: CMAKE.configure,
                        options: { tree, presets: configures },
                        configurations: Record.fromIterableWith(planned, (plan) => [plan.name, { presets: [plan.configure] }] as const),
                        parallelism: false,
                        inputs: SOURCES,
                        metadata: {
                            description:
                                'Configures the tree of each available configure preset at once with cmake --preset, or of the one a configuration names, which installs the packages the preset states, writes the compile_commands.json clangd and clang-tidy read, and records the tree whose File API reply the graph reads',
                            help: { command: 'cmake --help', example: { args: ['--fresh'] } },
                        },
                    },
                }),
            },
            upgrade: {
                ...(manifests.length > 0 && {
                    vcpkg: {
                        executor: EXECUTORS.upgrade,
                        options: { cwd: root, commands: manifests.map((manifest) => ['vcpkg', 'x-update-baseline', `--x-manifest-root=${locate(root, posix.dirname(manifest))}`]).map((apply) => ({ apply, preview: [...apply, '--dry-run', '--quiet'] })) },
                        inputs: [...registries.map(templated('.')), { externalDependencies: [] }],
                        metadata: { description: `Moves the baselines of ${manifests.join(', ')} to the newest commit of each registry with vcpkg x-update-baseline`, help: { command: 'vcpkg help x-update-baseline', example: { options: { dryRun: true } } } },
                    },
                }),
            },
            attach: { ...(packing.length > 0 && { gh: { dependsOn: ['pack--cpack'] } }) },
        };
        const released = packing.some(({ member }) => member.versioned);
        const files = Array.dedupe([...presets, ...rows.flatMap(({ configuration, member }) => [...configuration.inputs.filter((input) => (findProjectForPath(input, roots) ?? tree) === tree), ...member.inputs])]).filter((file) => !inside(root)(file));
        const project = projected(root, 'cmake', tools, anchor, {
            ...(name !== undefined && { name }),
            tags: [...(building.length + linted.length > 0 ? ['technology:cmake'] : []), ...(released ? tagged(context.nxJsonConfiguration) : [])],
            ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
            namedInputs: { default: [...(getNamedInputs(resolve(context.workspaceRoot, root), context)['default'] ?? ['{projectRoot}/**/*']), ...files.map(templated('.')), { env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, PLATFORM] },
        });
        return [root, Option.liftPredicate(project, () => rows.some(({ member }) => member.hasAbstractTargets) || Object.values(tools).some((held) => !Record.isEmptyRecord(held)))] as const;
    });
    return Record.getSomes(projects);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { inferProjects };
