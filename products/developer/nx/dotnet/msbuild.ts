import { dirname, posix, resolve } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { isCI } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import type { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { parseXml, XmlElement, XmlText } from '@rgrove/parse-xml';
import { Array, Cause, Config, Duration, Effect, Filter, Function, Record, Result, Schema, SchemaGetter, Stream, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PROJECT_EXTENSIONS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const SOLUTION_EXTENSIONS = ['.sln', '.slnx'];

// --- [TYPES] ---------------------------------------------------------------------------

const Platforms = Schema.Array(Schema.String).pipe(Schema.decodeTo(Schema.Array(NxWorkspace.Platform), { decode: SchemaGetter.transform((values: readonly string[]) => Array.dedupe(Array.filterMap(values, Filter.fromPredicateOption(NxWorkspace.platform)))), encode: SchemaGetter.passthroughSubtype() }));
const Lookups = Schema.Struct(Struct.Record(['missing', 'present', 'variables'], Schema.Array(Schema.String)));
const BuildConfiguration = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'documents'], Schema.Array(Schema.String)), platforms: Platforms });

const Project = Schema.Struct({
    ...Struct.Record(['file', 'name', 'language', 'platform', 'targetExt', 'testResults', 'assets', 'artifacts', 'artifactsName'], Schema.String),
    ...Struct.Record(['test', 'packable', 'publishable', 'portable'], Schema.Boolean),
    ...Struct.Record(['version', 'testHost', 'benchHost'], Schema.NullOr(Schema.String)),
    ...Struct.Record(['inputs', 'testInputs', 'assemblies', 'imports', 'bases', 'packages', 'locks', 'restored', 'boundLibraries', 'testPackages', 'environment', 'runtime', 'externalPaths', 'publishRuntimes'], Schema.Array(Schema.String)),
    nativeContent: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'configuration', 'path'], Schema.String), embedded: Schema.Boolean })),
    nativeAssets: Schema.Array(Schema.Struct({ ...Struct.Record(['project', 'file', 'archive', 'runtime'], Schema.String), ...Struct.Record(['local', 'bound'], Schema.Boolean) })),
    checks: Schema.Array(Schema.Struct({ target: Schema.String, platforms: Platforms })),
    workloads: Schema.Array(Schema.Struct({ id: Schema.String, sources: Schema.Array(Schema.String) })),
    ...Struct.Record(['platforms', 'nativeRuntimes'], Platforms),
    projectType: Schema.Literals(['application', 'library']),
    benchmarks: Schema.Array(Schema.Struct({ ...Struct.Record(['configuration', 'framework', 'platform', 'suite'], Schema.String), host: Schema.Boolean, arguments: Schema.Array(Schema.String) })),
    evaluated: BuildConfiguration,
    declared: Schema.Array(BuildConfiguration),
    implicit: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'configuration'], Schema.String), ...Struct.Record(['linked', 'copied', 'native'], Schema.Boolean) })),
    references: Schema.Array(Schema.Struct({ ...Struct.Record(['root', 'declared'], Schema.String), ...Struct.Record(['linked', 'copied', 'namedOutput'], Schema.Boolean) })),
    releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
    lookups: Lookups,
});

const Solution = Schema.Struct({ ...Struct.Record(['members', 'inputs', 'upgrade', 'configurations'], Schema.Array(Schema.String)), lookups: Lookups });
const Answer = Schema.Union([Project, Solution]);
const Report = Schema.fromJsonString(Schema.Struct({ nodes: Schema.Array(Project), solutions: Schema.Record(Schema.String, Solution), failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const childrenNamed = (parent: XmlElement | null, name: string) => (parent?.children ?? []).filter((child) => child instanceof XmlElement).filter((child) => child.name === name);
const globFor = (extensions: readonly string[]) => `**/*{${extensions.join(',')}}`;

const decodeVersion = Effect.fnUntraced(function* ({ text, file }: { readonly text: string; readonly file: string }) {
    const { root } = yield* Effect.try({ try: () => parseXml(text, { includeOffsets: true }), catch: NxError.undecodable(file) });
    const values = childrenNamed(root, 'PropertyGroup')
        .flatMap((group) => childrenNamed(group, 'Version'))
        .flatMap(({ children }) => children.filter((child) => child instanceof XmlText));
    const versionNode = yield* Effect.fromOption(
        Array.findLast(values, (value) => String.isNonEmpty(value.text.trim())),
        () => NxError.of({ _tag: 'Missing', expected: 'Version in a PropertyGroup' }, file),
    );
    const version = versionNode.text.trim();
    const source = text.slice(versionNode.start, versionNode.end);
    const written = source.includes(version) ? version : source.trim();
    const start = versionNode.start + source.indexOf(written);
    return { version, start, end: start + written.length };
});

const MSBuild = {
    projects: globFor(PROJECT_EXTENSIONS),
    manifests: globFor([...PROJECT_EXTENSIONS, ...SOLUTION_EXTENSIONS]),
    isProject: (file: string) => PROJECT_EXTENSIONS.includes(posix.extname(file).toLowerCase()),
    isSolution: (file: string) => SOLUTION_EXTENSIONS.includes(posix.extname(file).toLowerCase()),
    evaluate: ({ workspaceRoot, configFiles, glob, answers }: Pick<Plugin['Context'], 'workspaceRoot' | 'configFiles' | 'glob' | 'answers'>) => {
        const evaluated = Effect.gen(function* () {
            const { MsbuildAnalyzer } = yield* Effect.promise(() => import('#/msbuild-analyzer'));
            const analyzer = yield* MsbuildAnalyzer.locateEvaluator(workspaceRoot);
            const files = Array.dedupe([...configFiles, ...(yield* glob([globFor(SOLUTION_EXTENSIONS)])).flat()]);
            const settings = new Map<string, readonly string[]>();
            const filesAbove = (file: string) => settings.getOrInsertComputed(posix.dirname(file), MsbuildAnalyzer.settingsGlobs);
            const installed = Function.memoize((project: typeof Project.Type) => [...project.externalPaths, ...(project.restored.length > 0 ? project.restored : [project.assets]).map((path) => resolve(workspaceRoot, path))]);
            const track = (answer: typeof Answer.Type, file: string, extra: Partial<Record.ReadonlyRecord<'files' | 'listings' | 'installed', readonly string[]>> & { readonly projects?: readonly (typeof Project.Type)[] } = {}) => {
                const dependencies = extra.projects?.filter((project) => project.file !== file) ?? [];
                const projects = 'members' in answer ? dependencies : [answer, ...dependencies];
                const inputs = 'members' in answer ? [file, ...answer.members, ...answer.inputs, ...answer.upgrade] : [];
                const lookups = [answer.lookups, ...dependencies.map(Struct.get('lookups'))];
                const sources = Array.dedupe([...inputs, ...projects.flatMap((project) => [project.file, ...project.imports, ...project.locks]), ...lookups.flatMap(Struct.get('missing')), ...(extra.files ?? [])]);
                const variables = Array.dedupe(lookups.flatMap(Struct.get('variables')).map(String.toUpperCase));
                return {
                    sources: [...Array.dedupe([...filesAbove(file), ...dependencies.flatMap((project) => filesAbove(project.file))]), ...sources.map(escapeGlob), ...analyzer.sources],
                    listings: Array.dedupe([...(extra.listings ?? []), ...lookups.flatMap(Struct.get('present'))]).map(escapeGlob),
                    installed: Array.dedupe([...analyzer.installed, ...projects.flatMap(installed), ...(extra.installed ?? [])]),
                    executables: ['dotnet'],
                    environment: ['DOTNET_ROOT', ...MsbuildAnalyzer.variables, ...variables.toSorted().map((ignoreCase) => ({ ignoreCase }))],
                };
            };
            const answered = yield* answers({
                name: NxWorkspace.readPackageManifest(import.meta.url).name,
                key: dirname(analyzer.binary),
                schema: Answer,
                files,
                tracks: track,
                answer: Effect.fnUntraced(function* (stale) {
                    const input = [stale, Array.difference(files, stale)].map(Array.join('\n')).join('\n\n');
                    const { stdout } = yield* runProcess([analyzer.dotnet, analyzer.binary, workspaceRoot], { cwd: workspaceRoot, env: MsbuildAnalyzer.environment, stdin: Stream.encodeText(Stream.make(input)) });
                    const { nodes, solutions, failures } = yield* NxWorkspace.decode(Report, NxWorkspace.relativize(workspaceRoot, analyzer.binary))(stdout);
                    return { ...Record.fromIterableWith(nodes, (node) => [node.file, Result.succeed(node)]), ...Record.map(solutions, (solution) => Result.succeed(solution)), ...Record.fromIterableWith(failures, ({ file, message }) => [file, Result.fail(new Cause.UnknownError(file, message))]) };
                }),
            });
            const [evaluatedAnswers, evaluationErrors] = Array.partition(answered, ([file, answer]) => Result.mapBoth(answer, { onFailure: (error) => [file, error] as const, onSuccess: (evaluation) => [file, evaluation] as const }));
            const [solutions, projects] = Array.partition(evaluatedAnswers, ([file, answer]) => ('members' in answer ? Result.succeed([file, answer] as const) : Result.fail(answer)));
            const errors = new Map(evaluationErrors);
            const nodes = projects.map((node) => {
                const modes = (node.publishable || node.packable) && node.evaluated.configuration.toLowerCase() === 'release' ? [node.evaluated, ...node.declared] : node.declared;
                const configurations = Record.fromIterableWith(modes, (entry) => [entry.configuration.toLowerCase(), entry]);
                const [nativeAssets, staged] = Array.partition(
                    node.nativeAssets,
                    Filter.fromPredicate((asset) => asset.local),
                );
                const producers = new Set(nativeAssets.map(Struct.get('project')));
                const nativeBuilds = node.implicit.filter(({ native, name }) => native && producers.has(name));
                return { ...node, root: posix.dirname(node.file), released: node.version !== null && node.packable, nativeAssets, staged, nativeBuilds, configurations, configurationPlatforms: Record.filter(Record.map(configurations, Struct.get('platforms')), Array.isReadonlyArrayNonEmpty) };
            });
            type Node = (typeof nodes)[number];
            const roots = new Map(nodes.map((node) => [node.root, node] as const));
            const referencesOf = Function.memoize((node: Node) => node.references.flatMap((reference) => Array.fromNullishOr(roots.get(reference.root)).map((target) => ({ ...reference, node, target }))));
            const reachable = (start: readonly Node[], follow: (reference: ReturnType<typeof referencesOf>[number]) => boolean = Function.constTrue, excludeStart = false) => Traversal.from(start, (project) => referencesOf(project).values().filter(follow).map(Struct.get('target')), excludeStart);
            return {
                analyzer: { ...Struct.pick(MsbuildAnalyzer, ['environment', 'maxCpuCount']), cli: (yield* MsbuildAnalyzer.sdk(workspaceRoot)).cli },
                program: analyzer.program.map((sources) => posix.join('{workspaceRoot}', sources)),
                stamp: track,
                solutions: Record.fromEntries(solutions),
                nodes,
                byFile: new Map(nodes.map((node) => [node.file, node] as const)),
                referencesOf,
                reachable,
                runtimeProjects: (node: Node) => reachable([node], (reference) => reference.linked && (reference.node !== node || reference.copied)),
                archives: (closure: readonly Node[]) => {
                    const assets = closure.flatMap((project) => project.nativeAssets).filter(({ archive }) => archive !== '');
                    return { projects: Array.dedupe(assets.map(Struct.get('project'))), files: Record.fromIterableWith(assets, ({ file, archive }) => [posix.basename(file), archive]) };
                },
                refuse: (file: string) => Effect.fail(errors.get(file) ?? NxError.of({ _tag: 'Missing', expected: file }, 'MSBuild')),
            };
        });
        return Effect.flatMap(Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds)), (duration) =>
            Effect.timeoutOrElse(evaluated, { duration, orElse: () => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(duration)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, 'MSBuild') }),
        );
    },
    version: {
        decode: decodeVersion,
        read: ({ manifest }: { readonly manifest: { readonly version: string } }) => manifest.version,
        write: ({ text, manifest: { start, end } }: { readonly text: string; readonly manifest: { readonly start: number; readonly end: number } }, version: string) => `${text.slice(0, start)}${version}${text.slice(end)}`,
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
