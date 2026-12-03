import { join, posix, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { normalizePath, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getNamedInputs, hashObject, quoteShellArg } from '@nx/devkit/internal';
import { infer, type Workspace } from '@rasm/nx/inference';
import { Array, Effect, FileSystem, Option, Record, Struct } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { findReply } from '#/file-api';
import { evaluate, MANIFEST } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = Effect.Success<ReturnType<typeof evaluate>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCES = ['default', '^default'];
const HOST = [{ env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, 'platform'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, at: string) => posix.relative(base, at) || '.';

const inferTarget = <R extends { readonly configuration: { readonly name: string } }>(name: string, rows: readonly R[], options: (row: R) => object, target: TargetConfiguration): Readonly<Record<string, TargetConfiguration>> =>
    Array.match(rows, {
        onEmpty: () => ({}),
        onNonEmpty: (held) => ({
            [name]: { executor: 'cmake', options: options(held[0]), configurations: Record.fromIterableWith(held, (row) => [row.configuration.name, options(row)] as const), defaultConfiguration: held[0].configuration.name, parallelism: false, inputs: SOURCES, ...target },
        }),
    });

const workspacePath = (at: string) => posix.join('{workspaceRoot}', at);

const inferProjects = ({ tree, name: top, presets, planned, configures, readings }: Entry, workspace: Workspace) => {
    const configurations = planned.flatMap((plan) => readings.filter(({ preset }) => preset === plan.configure).map((reading) => ({ ...reading, ...plan, lint: { configure: plan.configure, build: plan.build === undefined ? [locate(tree, reading.folder)] : ['--preset', plan.build] } })));
    const roots = new Map([tree, ...configurations.flatMap(({ members }) => members.map(Struct.get('root')))].map((root) => [root, root] as const));
    const projects = Record.fromIterableWith(roots.keys(), (root) => {
        const rows = configurations.flatMap((configuration) =>
            configuration.members.filter((member) => member.root === root).map((member) => ({ configuration, member, test: member.tested ? configuration.test : undefined, built: { tree, configure: configuration.configure, ...(member.targets.length > 0 && { build: configuration.lint.build }) } })),
        );
        const name = rows[0]?.member.name ?? top;
        const contained = rows.filter(({ configuration }) => isContainedRelativePath(configuration.folder));
        const building = contained.filter(({ member, configuration }) => configuration.tidy.length === 0 && member.targets.length + member.artifacts.length > 0).toSorted((left, right) => Number(right.test !== undefined) - Number(left.test !== undefined));
        const linted = contained.filter(({ member, configuration }) => configuration.tidy.some(({ language }) => member.languages.includes(language)));
        const tested = contained.flatMap((row) => Array.fromNullishOr(row.test).map((preset) => ({ ...row, preset })));
        const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && other.targets.length > 0 && other.directory !== member.directory && ancestorDirectories(other.directory).includes(member.directory)).map(Struct.get('name'))));
        const packing = Array.dedupeWith(
            building.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset }))),
            (left, right) => left.preset === right.preset,
        );
        const manifests = Array.dedupe(configurations.flatMap(({ manifest }) => Array.fromNullishOr(manifest)).filter((manifest) => findProjectForPath(manifest, roots) === root));
        const launched = linted.flatMap(({ configuration }) => configuration.tidy);
        const programs = Array.dedupe(launched.flatMap(({ launcher }) => launcher.split(';', 1))).filter((program) => !posix.isAbsolute(program));
        const configs = launched.flatMap(({ config }) =>
            config === undefined
                ? [...ancestorDirectories(root), posix.join(root, '**')].map((at) => posix.join(at, '.clang-tidy'))
                : [normalizePath(config)]
                      .filter(posix.isAbsolute)
                      .map((file) => posix.relative(normalizePath(workspace.workspaceRoot), file))
                      .filter(isContainedRelativePath),
        );
        const configuring = root === tree && configures.length > 0;
        const configured = {
            executor: 'configure',
            parallelism: false,
            inputs: [...Array.dedupe([...presets, ...configurations.flatMap(({ inputs, globs }) => [...inputs, ...globs])]).map(workspacePath), { input: 'lists', projects: Array.dedupe(configurations.flatMap(({ members }) => members.map(Struct.get('name')))) }, ...HOST],
        };
        const linting = { executor: 'clang-tidy', configurations: Record.fromIterableWith(linted, ({ configuration }) => [configuration.name, { presets: [configuration.lint] }] as const), parallelism: false, inputs: SOURCES };
        const linters = { tree, presets: linted.map(({ configuration }) => configuration.lint) };
        const targets: Readonly<Record<string, TargetConfiguration>> = {
            ...inferTarget('build--cmake', building, ({ built, member }) => ({ ...built, outputs: member.artifacts.map(workspacePath) }), {
                cache: true,
                metadata: building.some(({ member }) => member.targets.length > 0)
                    ? { description: `Configures the tree of its configure preset with cmake --preset, then builds the targets of ${name} there with cmake --build`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } }
                    : { description: `Configures the tree of its configure preset with cmake --preset, whose vcpkg install builds port ${name} and installs the files vcpkg lists for it`, help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
            }),
            ...(configuring && {
                'check--cmake': {
                    ...configured,
                    options: { tree, presets: configures, graphed: true },
                    cache: true,
                    metadata: { description: 'Configures the tree of each available configure preset at once with cmake --preset, and fails where one lists a project the graph of the run lacks, as the run selected none of its tasks', help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
                },
                'configure--cmake': {
                    ...configured,
                    options: { tree, presets: configures },
                    configurations: Record.fromIterableWith(planned, (plan) => [plan.name, { presets: [plan.configure] }] as const),
                    metadata: {
                        description:
                            'Configures the tree of each available configure preset at once with cmake --preset, or of the one a configuration names, which installs the packages the preset states, writes the compile_commands.json clangd and clang-tidy read, and records the tree whose File API reply the graph reads',
                        help: { command: 'cmake --help', example: { args: ['--fresh'] } },
                    },
                },
            }),
            ...(linted.length > 0 && {
                'check--clang-tidy': {
                    ...linting,
                    options: linters,
                    cache: true,
                    inputs: [...SOURCES, ...Array.dedupe(configs).map(workspacePath), ...programs.map((program) => ({ runtime: `${quoteShellArg(program)} --version` }))],
                    metadata: {
                        description: `Configures the tree of each configure preset setting CMAKE_<LANG>_CLANG_TIDY in turn with cmake --preset, or of the one a configuration names, then builds the targets of ${name} there, whose compiles run clang-tidy and report its findings`,
                        help: { command: 'cmake --build', example: { args: ['--verbose'] } },
                    },
                },
                'fix--clang-tidy': {
                    ...linting,
                    options: { ...linters, fixes: true },
                    metadata: {
                        description: `Configures the tree of each configure preset setting CMAKE_<LANG>_CLANG_TIDY in turn with cmake --preset, or of the one a configuration names, then a tree of its own under its build folder, with clang-tidy findings as warnings and fixes exported through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, builds the targets of ${name} there, and applies the fixes with clang-apply-replacements --format`,
                        help: { command: 'clang-apply-replacements --help', example: { args: ['--ignore-insert-conflict'] } },
                    },
                },
            }),
            ...inferTarget('test--ctest', tested, ({ preset, member, configuration: { configure } }) => ({ tree, configure, commands: [['ctest', '--preset', preset, '--test-dir', locate(tree, member.directory)]] }), {
                cache: true,
                dependsOn: [...(building.length > 0 ? ['build--cmake'] : []), ...(covered.length > 0 ? [{ projects: covered, target: 'build--cmake' }] : [])],
                inputs: [...SOURCES, ...(covered.length > 0 ? [{ input: 'default', projects: covered }] : [])],
                metadata: { description: `Configures the tree of its configure preset with cmake --preset, then runs the tests of the build folder of ${name} with ctest under the test preset of its workflow`, help: { command: 'ctest --help', example: { args: ['--output-on-failure'] } } },
            }),
            ...inferTarget(
                'install--cmake',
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
            ...inferTarget(
                'pack--cpack',
                packing,
                ({ preset, built, member: { directory }, configuration: { folder } }) => {
                    const archives = workspace.options.outputPath === undefined ? posix.join(directory, 'packages') : posix.join(workspace.options.outputPath, 'cpack');
                    const packed = ['cpack', '--preset', preset, '--config', locate(folder, posix.join(directory, 'CPackConfig.cmake')), '-B', locate(folder, directory), '-D', `CPACK_OUTPUT_FILE_PREFIX=${locate(folder, archives)}`];
                    return { ...built, commands: [['cmake', '-E', 'rm', '-rf', locate(tree, archives)], packed], outputs: [archives] };
                },
                {
                    cache: true,
                    metadata: {
                        description: `Configures the tree of its configure preset with cmake --preset, builds the targets of ${name}, and packs its install tree with cpack under the package preset, which names the archive, into an emptied folder`,
                        help: { command: 'cpack --help', example: { args: ['--verbose'] } },
                    },
                },
            ),
            ...(manifests.length > 0 && {
                'upgrade--vcpkg': {
                    options: { cwd: root, commands: manifests.map((manifest) => ['vcpkg', 'x-update-baseline', `--x-manifest-root=${locate(root, posix.dirname(manifest))}`]).map((apply) => ({ apply, preview: [...apply, '--dry-run', '--quiet'] })) },
                    inputs: manifests.map((manifest) => workspacePath(posix.join(posix.dirname(manifest), '{vcpkg,vcpkg-configuration}.json'))),
                    metadata: { description: `Moves the baselines of ${manifests.join(', ')} to the newest commit of each registry with vcpkg x-update-baseline`, help: { command: 'vcpkg help x-update-baseline', example: { options: { dryRun: true } } } },
                },
            }),
        };
        const released = packing.some(({ member }) => member.versioned);
        const files = Array.dedupe([...presets, ...rows.flatMap(({ configuration, member }) => [...configuration.inputs.filter((input) => (findProjectForPath(input, roots) ?? tree) === tree), ...member.inputs])]).filter((file) => !ancestorDirectories(file).includes(root));
        const project = {
            name,
            tags: building.length + linted.length > 0 ? ['technology:cmake'] : [],
            metadata: { technologies: ['cmake'] },
            ...(released && { release: {} }),
            namedInputs: { default: [...(getNamedInputs(resolve(workspace.workspaceRoot, root), workspace)['default'] ?? ['{projectRoot}/**/*']), ...files.map(workspacePath), ...HOST], lists: [posix.join('{projectRoot}', MANIFEST)] },
            targets,
        };
        return [root, Option.liftPredicate(project, () => rows.some(({ member }) => member.hasAbstractTargets) || !Record.isEmptyRecord(targets))] as const;
    });
    return Record.getSomes(projects);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, '**/CMakePresets.json', function* (files, workspace) {
    const fs = yield* FileSystem.FileSystem;
    const readReplies = Effect.fnUntraced(function* ({ tree, configures, variables }: Entry) {
        const replies = yield* Effect.forEach(configures, (preset) => Effect.catchNoSuchElement(findReply(workspace.workspaceRoot, tree, preset)));
        return [hashObject({ platform, replies, values: variables.map((variable) => env[variable]) })];
    });
    const trees = yield* Effect.filter(files, (file) => fs.exists(join(workspace.workspaceRoot, posix.dirname(file), MANIFEST)), { concurrency: 'unbounded' });
    const entries = yield* workspace.forEach(trees, (file) => workspace.memoize(file, evaluate(workspace.workspaceRoot, file), readReplies));
    const edges = entries.flatMap(([, { readings }]) => readings).flatMap(Struct.get('edges'));
    yield* workspace.link(() => Array.dedupeWith(edges, (left, right) => left.source === right.source && left.target === right.target));
    return entries.map(([file, entry]) => [file, { projects: inferProjects(entry, workspace) }]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
