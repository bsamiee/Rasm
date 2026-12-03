import { basename, dirname, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/files';
import { aggregated, type Anchor, EXECUTORS, executors, PLATFORM, templated } from '@rasm/nx/inference';
import { line } from '@rasm/nx/runtime';
import { Array, Option, Record, Schema } from 'effect';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOTNET = executors(plugin.name, collection.executors);
const ANALYZER = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));

// --- [MODELS] --------------------------------------------------------------------------

const Tracking = Schema.Struct({ shipped: Schema.String, unshipped: Schema.String });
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
        references: Schema.Array(Schema.Struct({ root: Schema.String, declared: Schema.String, linked: Schema.Boolean })),
        inputs: Schema.Array(Schema.String),
        loaded: Schema.Array(Schema.String),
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
        releases: Schema.NullOr(Tracking),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const metadata = (verb: string, description: string) => ({ description, help: { command: `dotnet ${verb} --help`, example: { args: ['--verbosity', 'detailed'] } } });

const targets = (node: Node, closure: readonly Node[], listed: Option.Option<string>, anchor: Anchor) => {
    const root = dirname(node.file);
    const project = posix.join('{projectRoot}', basename(node.file));
    const verb = node.publishable ? 'publish' : 'build';
    const hash = (files: readonly string[], ...rows: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [
        'default',
        ...rows,
        ...node.bases.filter((base) => root !== '.' && inside(root)(base) && posix.relative(root, base) !== '').map((base) => `!${posix.join('{projectRoot}', posix.relative(root, base), '**')}`),
        { runtime: 'dotnet --version' },
        ...node.environment.map((env) => ({ env })),
        ...node.runtime.map((runtime) => ({ runtime })),
        { externalDependencies: [] },
        ...files.map((input) => posix.join('{workspaceRoot}', input)),
        ...Option.toArray(listed).map((at) => ({ runtime: `git hash-object --no-filters --stdin-paths < ${quoteShellArg(at)}` })),
    ];
    const configure = <A extends object>(state: (mode: Node['evaluated']) => A) => ({ options: state(node.evaluated), configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), state(mode)] as const) });
    const compile = <A extends { readonly outputs: readonly string[] }>(state: (mode: Node['evaluated']) => A) => {
        const { options, configurations } = configure((mode) => ({ project, ...state(mode) }));
        return { executor: DOTNET.build, options, configurations, outputs: Array.makeBy(Math.max(...[options, ...Object.values(configurations)].map(({ outputs }) => outputs.length)), (index) => `{options.outputs.${index}}`), cache: true, inputs: hash(node.inputs, '^default', PLATFORM) };
    };
    const format = { executor: DOTNET.format, options: { project, ...(node.frameworks.length > 1 && { frameworks: node.frameworks }) }, dependsOn: ['build--dotnet'], inputs: hash(node.inputs, '^default') };
    return aggregated(
        {
            build: {
                dotnet: {
                    ...compile(({ configuration, outputs, published, documents }) => {
                        const assigned = closure.map((each) => [each.file, Array.findFirst(each.declared, (mode) => mode.configuration.toLowerCase() === configuration.toLowerCase()).pipe(Option.getOrElse(() => each.evaluated)).configuration, each.platform] as const);
                        return {
                            command: [verb, '--configuration', configuration],
                            outputs: [...outputs, ...published, ...documents],
                            solution: assigned.every(([, held]) => held === configuration) ? {} : Record.fromIterableWith(assigned, ([file, held, platform]) => [file, `${held}|${platform}`] as const),
                        };
                    }),
                    dependsOn: ['^build--dotnet', ...Array.match(node.implicit, { onEmpty: () => [], onNonEmpty: (projects) => [{ projects: [...projects], target: 'build--*' }] })],
                    metadata: metadata(verb, `${node.publishable ? 'Builds and publishes' : 'Builds'} ${node.name} and its references in one MSBuild run with dotnet ${verb}, in configuration ${node.evaluated.configuration} unless the run names another the project declares`),
                },
            },
            pack: {
                ...(node.packable && {
                    dotnet: {
                        ...compile(({ configuration, packed }) => ({ command: ['pack', '--no-build', '-restore', '--configuration', configuration], outputs: [posix.join(packed, '*.nupkg')] })),
                        dependsOn: ['build--dotnet'],
                        metadata: metadata('pack', `Packs the build build--dotnet wrote for ${node.name} into its PackageOutputPath with dotnet pack --no-build, which compiles nothing`),
                    },
                }),
            },
            check: {
                'dotnet-build': {
                    executor: 'nx:noop',
                    dependsOn: ['build--dotnet'],
                    inputs: hash(node.inputs, '^default', PLATFORM),
                    metadata: metadata('build', `Checks ${node.name} through the compile of build--dotnet, which fails on each compiler error, every warning included under TreatWarningsAsErrors`),
                },
                'dotnet-format': {
                    ...format,
                    options: { ...format.options, commands: [['format', 'style', '--verify-no-changes']] },
                    cache: true,
                    metadata: metadata('format', `Fails on each IDE code style finding of warning severity or higher in ${node.name}, those no code fix resolves included, with dotnet format style --verify-no-changes run once per target framework, as no build runs IDE rules`),
                },
            },
            test: {
                ...(node.test && {
                    dotnet: {
                        executor: 'nx:run-commands',
                        ...configure(({ configuration }) => ({
                            parallel: false,
                            cwd: '{projectRoot}',
                            commands: [
                                { command: line(['dotnet', 'restore', '--no-dependencies', `-p:Configuration=${configuration}`]), forwardAllArgs: false },
                                ...node.results.map((at) => ({ command: line(['node', '--eval', `const d = process.argv[1]; fs.existsSync(d) && fs.globSync('**/*.trx', { cwd: d }).forEach((f) => fs.rmSync(path.join(d, f)))`, posix.relative(root, at)]), forwardAllArgs: false })),
                                line(['dotnet', 'test', '--no-build', '--configuration', configuration]),
                            ],
                        })),
                        dependsOn: ['build--dotnet'],
                        cache: true,
                        inputs: hash(node.loaded, { dependentTasksOutputFiles: '**/*', transitive: true }, PLATFORM),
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
                    ...format,
                    options: {
                        ...format.options,
                        commands: [
                            ['format', 'style'],
                            ['format', 'analyzers'],
                        ],
                    },
                    parallelism: false,
                    metadata: metadata('format', `Applies the code style and analyzer fixes of ${node.name} with dotnet format style and analyzers, one task at a time, as concurrent runs editing a source file two projects compile keep the edits of one run alone`),
                },
            },
            attach: { ...(node.packable && { gh: { dependsOn: ['pack--dotnet'] } }) },
        },
        'dotnet',
        anchor,
        {
            ...(node.packable &&
                node.pushed && {
                    'nx-release-publish': {
                        executor: EXECUTORS['release-publish'],
                        options: { publish: ['dotnet', 'nuget', 'push', '--skip-duplicate'], credential: 'NUGET_API_KEY', flag: '--api-key' },
                        dependsOn: ['pack--dotnet', '^nx-release-publish'],
                        inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }],
                        metadata: {
                            technologies: ['dotnet', node.language],
                            description: `Pushes the package pack--dotnet wrote for ${node.name} to the default push source NuGet resolves under the key NUGET_API_KEY holds with dotnet nuget push --skip-duplicate, and names NUGET_API_KEY and pushes nothing where it is unset`,
                            help: { command: 'dotnet nuget push --help', example: { options: { dryRun: true } } },
                        },
                    },
                }),
        },
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ANALYZER, Node, targets, Tracking };
