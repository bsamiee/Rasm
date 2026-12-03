import { basename, dirname, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { below, EXECUTORS, executors, line, PLATFORM, templated, type Verbs } from '@rasm/nx/inference';
import { Array, Config, Effect, FileSystem, Option, Record, Schema } from 'effect';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOTNET = executors(plugin.name, collection.executors);
const CREDENTIAL = 'NUGET_API_KEY';
const ANALYZER = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));
const ENVIRONMENT = { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1', DOTNET_DbgEnableMiniDump: '1', DOTNET_DbgMiniDumpType: '1', DOTNET_EnableCrashReport: '1' } as const;
const TEMPORARY = { variable: 'CACHE_DIR', segments: plugin.name.split('/') } as const;
const dumping = Effect.flatMap(Effect.all([FileSystem.FileSystem, Config.option(Config.String('DOTNET_DbgMiniDumpName'))]), ([fs, named]) => Option.match(named, { onNone: () => Effect.void, onSome: (at) => fs.makeDirectory(dirname(at), { recursive: true }) }));

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Struct({ configuration: Schema.String, outputs: Schema.Array(Schema.String), published: Schema.Array(Schema.String), documents: Schema.Array(Schema.String), packed: Schema.String });
class Node extends Schema.Opaque<Node>()(
    Schema.Struct({
        file: Schema.String,
        name: Schema.String,
        language: Schema.String,
        platform: Schema.String,
        frameworks: Schema.Array(Schema.String),
        test: Schema.Boolean,
        packable: Schema.Boolean,
        publishable: Schema.Boolean,
        pushed: Schema.Boolean,
        versioned: Schema.Boolean,
        evaluated: Mode,
        declared: Schema.Array(Mode),
        references: Schema.Array(Schema.Struct({ root: Schema.String, declared: Schema.String, linked: Schema.Boolean.annotate({ description: 'Whether the reference loads the output assembly of its project, false where ReferenceOutputAssembly is false and the reference orders a build or packs an output alone' }) })),
        inputs: Schema.Array(Schema.String),
        loaded: Schema.Array(Schema.String),
        catalogs: Schema.Array(Schema.String),
        bases: Schema.Array(Schema.String),
        packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
        locks: Schema.Array(Schema.String),
        restored: Schema.Array(Schema.String),
        results: Schema.Array(Schema.String),
        platforms: Schema.Array(Schema.String),
        implicit: Schema.Array(Schema.String),
        tags: Schema.Array(Schema.String),
        environment: Schema.Array(Schema.String),
        runtime: Schema.Array(Schema.String),
        external: Schema.Array(Schema.String),
        releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const metadata = (verb: string, description: string) => ({ description, help: { command: `dotnet ${verb} --help`, example: { args: ['--verbosity', 'detailed'] } } });

const written = (...modes: readonly { readonly outputs: readonly string[] }[]) => Array.makeBy(Math.max(0, ...modes.map(({ outputs }) => outputs.length)), (index) => `{options.outputs.${index}}`);

const targets = (node: Node, solution: (configuration: string) => Readonly<Record<string, string>>, listed: Option.Option<string>): Verbs => {
    const root = dirname(node.file);
    const project = posix.join('{projectRoot}', basename(node.file));
    const hashed = (upstream: NonNullable<TargetConfiguration['inputs']>[number], files: readonly string[], ...hosts: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [
        'default',
        upstream,
        ...node.bases.filter((base) => root !== '.' && below(root)(base)).map((base) => `!${posix.join('{projectRoot}', posix.relative(root, base), '**')}`),
        { runtime: 'dotnet --version' },
        ...node.environment.map((env) => ({ env })),
        ...node.runtime.map((runtime) => ({ runtime })),
        ...hosts,
        { externalDependencies: [] },
        ...files.map((input) => posix.join('{workspaceRoot}', input)),
        ...Option.toArray(listed).map((at) => ({ runtime: `${line(['git', 'hash-object', '--no-filters', '--stdin-paths'])} < ${quoteShellArg(at)}` })),
    ];
    const [inputs, compiled, executed] = [hashed('^default', node.inputs), hashed('^default', node.inputs, PLATFORM), hashed({ dependentTasksOutputFiles: '**/*', transitive: true }, node.loaded, PLATFORM)];
    const moded = <A extends object>(each: (mode: Node['evaluated']) => A) => ({ options: each(node.evaluated), configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), each(mode)] as const) });
    const verb = node.publishable ? 'publish' : 'build';
    const built = moded(({ configuration, outputs, published, documents }) => ({
        project,
        command: [verb, '--configuration', configuration],
        outputs: [...outputs, ...published, ...documents],
        solution: solution(configuration),
    }));
    const packed = moded(({ configuration, packed: folder }) => ({ project, command: ['pack', '--no-build', '-restore', '--configuration', configuration], outputs: [posix.join(folder, '*.nupkg')] }));
    const tested = moded(({ configuration }) => ({
        commands: [
            { command: line(['dotnet', 'restore', '--no-dependencies', `-p:Configuration=${configuration}`]), forwardAllArgs: false },
            ...node.results.map((at) => ({ command: line(['node', '--eval', `const d = process.argv[1]; fs.existsSync(d) && fs.globSync('**/*.trx', { cwd: d }).forEach((f) => fs.rmSync(path.join(d, f)))`, posix.relative(root, at)]), forwardAllArgs: false })),
            line(['dotnet', 'test', '--no-build', '--configuration', configuration]),
        ],
    }));
    const formatted = (commands: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<string>>, description: string): TargetConfiguration => ({
        executor: DOTNET.format,
        options: { commands, project, ...(node.frameworks.length > 1 && { frameworks: node.frameworks }), temporary: TEMPORARY },
        dependsOn: ['build--dotnet'],
        inputs,
        metadata: metadata(Array.headNonEmpty(Array.headNonEmpty(commands)), description),
    });
    return {
        build: {
            dotnet: {
                executor: DOTNET.build,
                ...built,
                outputs: written(built.options, ...Object.values(built.configurations)),
                dependsOn: ['^build--dotnet', ...Array.match(node.implicit, { onEmpty: () => [], onNonEmpty: (projects) => [{ projects: [...projects], target: 'build--*' }] })],
                cache: true,
                inputs: compiled,
                metadata: metadata(verb, `${node.publishable ? 'Builds and publishes' : 'Builds'} ${node.name} and its references in one MSBuild run with dotnet ${verb}, in configuration ${node.evaluated.configuration} unless the run names another the project declares`),
            },
        },
        pack: {
            ...(node.packable && {
                dotnet: {
                    executor: DOTNET.build,
                    ...packed,
                    outputs: written(packed.options, ...Object.values(packed.configurations)),
                    dependsOn: ['build--dotnet'],
                    cache: true,
                    inputs: compiled,
                    metadata: metadata('pack', `Packs the build build--dotnet wrote for ${node.name} into its PackageOutputPath with dotnet pack --no-build, which compiles nothing`),
                },
            }),
        },
        check: {
            'dotnet-build': {
                executor: 'nx:noop',
                dependsOn: ['build--dotnet'],
                inputs: compiled,
                metadata: metadata('build', `Checks ${node.name} through the compile of build--dotnet, which fails on each compiler error, every warning included under TreatWarningsAsErrors`),
            },
            'dotnet-format': {
                ...formatted([['format', 'style', '--verify-no-changes']], `Fails on each IDE code style finding of warning severity or higher in ${node.name}, those no code fix resolves included, with dotnet format style --verify-no-changes run once per target framework, as no build runs IDE rules`),
                cache: true,
            },
        },
        test: {
            ...(node.test && {
                dotnet: {
                    executor: 'nx:run-commands',
                    options: { parallel: false, cwd: '{projectRoot}', ...tested.options },
                    configurations: tested.configurations,
                    dependsOn: ['build--dotnet'],
                    cache: true,
                    inputs: executed,
                    outputs: [...node.results.map(templated(root)), posix.join('{projectRoot}', '{options.results-directory}')],
                    metadata: metadata(
                        'test',
                        `Tests the build build--dotnet wrote for ${node.name} with dotnet test --no-build, after a locked restore of the project alone that fetches only packages the machine lacks and writes no lock file and after removing the TRX reports of the last run, which the test platform warns on overwriting, keeping its dumps, crash reports, and logs, cached under the binaries the builds wrote and the files loading the project reads, as sources and compiler settings reach the tests through those binaries alone`,
                    ),
                },
            }),
        },
        fix: {
            'dotnet-format': {
                ...formatted(
                    [
                        ['format', 'style'],
                        ['format', 'analyzers'],
                    ],
                    `Applies the code style and analyzer fixes of ${node.name} with dotnet format style and analyzers, one task at a time, as concurrent runs editing a source file two projects compile keep the edits of one run alone`,
                ),
                parallelism: false,
            },
        },
        clean: {
            dotnet: {
                configurations: { cache: { folders: [TEMPORARY] } },
                metadata: { description: `Under configuration cache empties the folder dotnet format runs take as TMPDIR, where Roslyn's MSBuild build host leaves the socket of its named pipe` },
            },
        },
        attach: { ...(node.packable && { gh: { dependsOn: ['pack--dotnet'] } }) },
    };
};

const publishing = (node: Node): Readonly<Record<string, TargetConfiguration>> =>
    node.packable && node.pushed
        ? {
              'nx-release-publish': {
                  executor: EXECUTORS.publish,
                  options: { publish: ['dotnet', 'nuget', 'push', '--skip-duplicate'], credential: CREDENTIAL, flag: '--api-key' },
                  dependsOn: ['pack--dotnet', '^nx-release-publish'],
                  inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }],
                  metadata: {
                      technologies: ['dotnet', node.language],
                      description: `Pushes the package pack--dotnet wrote for ${node.name} to the default push source NuGet resolves under the key ${CREDENTIAL} holds with dotnet nuget push --skip-duplicate, and names ${CREDENTIAL} and pushes nothing where it is unset`,
                      help: { command: 'dotnet nuget push --help', example: { options: { dryRun: true } } },
                  },
              },
          }
        : {};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ANALYZER, dumping, ENVIRONMENT, Node, publishing, targets };
