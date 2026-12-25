import { dirname, posix, resolve } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { isCI } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import type { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Duration, Effect, Filter, Match, Option, Record, Result, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

const Systems = Schema.Array(Schema.String).pipe(Schema.decodeTo(Schema.Array(NxWorkspace.Platform), { decode: SchemaGetter.transform((values: readonly string[]) => Array.dedupe(Array.filterMap(values, Filter.fromPredicateOption(NxWorkspace.platform)))), encode: SchemaGetter.passthroughSubtype() }));
const Lookups = Schema.Struct(Struct.Record(['missing', 'present', 'variables'], Schema.Array(Schema.String)));
const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'documents'], Schema.Array(Schema.String)), platforms: Systems });
const Project = Schema.Struct({
    ...Struct.Record(['file', 'name', 'language', 'platform', 'targetExt', 'testResults', 'assets', 'artifacts', 'artifactsName'], Schema.String),
    ...Struct.Record(['test', 'packable', 'publishable', 'portable'], Schema.Boolean),
    ...Struct.Record(['version', 'testHost', 'benchHost'], Schema.NullOr(Schema.String)),
    ...Struct.Record(['inputs', 'testInputs', 'supplied', 'assemblies', 'imports', 'bases', 'packages', 'locks', 'restored', 'nativeAssets', 'testPackages', 'environment', 'runtime', 'externalPaths'], Schema.Array(Schema.String)),
    checks: Schema.Array(Schema.Struct({ target: Schema.String, platforms: Systems })),
    ...Struct.Record(['platforms', 'nativeRuntimes'], Systems),
    projectType: Schema.Literals(['application', 'library']),
    benchmarks: Schema.Array(Schema.Struct({ ...Struct.Record(['configuration', 'framework', 'platform', 'suite'], Schema.String), host: Schema.Boolean, arguments: Schema.Array(Schema.String) })),
    evaluated: Mode,
    declared: Schema.Array(Mode),
    implicit: Schema.Array(Schema.Struct({ name: Schema.String, ...Struct.Record(['linked', 'copied'], Schema.Boolean) })),
    references: Schema.Array(Schema.Struct({ ...Struct.Record(['root', 'declared'], Schema.String), ...Struct.Record(['linked', 'copied', 'namedOutput'], Schema.Boolean) })),
    releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
    lookups: Lookups,
});
const Solution = Schema.Struct({ ...Struct.Record(['members', 'inputs', 'upgrade', 'configurations'], Schema.Array(Schema.String)), lookups: Lookups });
const Answer = Schema.Union([Project, Solution]);
const Report = Schema.fromJsonString(Schema.Struct({ nodes: Schema.Array(Project), solutions: Schema.Record(Schema.String, Solution), failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeVersion = ({ text, file }: { readonly text: string; readonly file: string }) =>
    Stream.make(text).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ positions: true })),
        Stream.runFold(
            () => ({ path: Array.empty<Xml.StartElement>(), last: Option.none<{ readonly version: string; readonly line: number; readonly column: number }>() }),
            ({ path, last }, event) =>
                Match.value(event).pipe(
                    Match.tag('StartElement', (start) => ({ path: [...path, start], last })),
                    Match.tag('EndElement', () => ({ path: path.slice(0, -1), last })),
                    Match.tag('Text', ({ text: value }) => {
                        const [, group, element, nested] = path;
                        const stated = group?.name === 'PropertyGroup' && element?.name === 'Version' && nested === undefined && String.isNonEmpty(value.trim());
                        return { path, last: stated ? Option.some({ version: value.trim(), line: element.line ?? 1, column: element.column ?? 1 }) : last };
                    }),
                    Match.orElse(() => ({ path, last })),
                ),
        ),
        Effect.flatMap(({ last }) => Effect.fromOption(last, () => NxError.of({ _tag: 'Missing', expected: 'Version in a PropertyGroup' }, file))),
        Effect.map(({ version, line, column }) => {
            const above = [...text.matchAll(/\r\n?|\n/gv)][line - 2];
            const tag = (above === undefined ? 0 : above.index + above[0].length) + column - 1;
            const start = text.indexOf(version, text.indexOf('>', tag));
            return { version, start, end: start + version.length };
        }),
    );

const MSBuild = {
    evaluate: ({ workspaceRoot, configFiles, glob, answers }: Pick<Plugin['Context'], 'workspaceRoot' | 'configFiles' | 'glob' | 'answers'>) => {
        const evaluated = Effect.gen(function* () {
            const analyzer = yield* MsbuildAnalyzer.locate(workspaceRoot);
            const files = Array.dedupe([...configFiles, ...(yield* glob(['**/*.{sln,slnx}'])).flat()]);
            const track = (answer: typeof Answer.Type, file: string) => {
                const own = 'members' in answer ? { files: [...answer.members, ...answer.inputs, ...answer.upgrade], installed: [] } : { files: [...answer.imports, ...answer.locks], installed: [...answer.externalPaths, ...answer.restored.map((at) => resolve(workspaceRoot, at))] };
                return { sources: [...MsbuildAnalyzer.settings(posix.dirname(file)), ...[file, ...own.files, ...answer.lookups.missing].map(escapeGlob), ...analyzer.sources], listings: answer.lookups.present.map(escapeGlob), installed: [...analyzer.installed, ...own.installed], executables: ['dotnet'] };
            };
            const environmentOf = (variables: readonly string[]) => [
                'DOTNET_ROOT',
                ...MsbuildAnalyzer.variables,
                ...Array.dedupe(variables.map(String.toUpperCase))
                    .toSorted()
                    .map((ignoreCase) => ({ ignoreCase })),
            ];
            const answered = yield* answers({
                name: NxWorkspace.readPackageManifest(import.meta.url).name,
                key: dirname(analyzer.binary),
                schema: Answer,
                files,
                tracks: (answer, file) => ({ ...track(answer, file), environment: environmentOf(answer.lookups.variables) }),
                answer: Effect.fnUntraced(function* (stale) {
                    const input = [stale, Array.difference(files, stale)].map(Array.join('\n')).join('\n\n');
                    const { stdout } = yield* run([analyzer.dotnet, analyzer.binary, workspaceRoot], { cwd: workspaceRoot, env: MsbuildAnalyzer.environment, stdin: Stream.encodeText(Stream.make(input)) });
                    const { nodes, solutions, failures } = yield* NxWorkspace.decode(Report, NxWorkspace.relativize(workspaceRoot, analyzer.binary))(stdout);
                    return { ...Record.fromIterableWith(nodes, (node) => [node.file, Result.succeed(node)]), ...Record.map(solutions, (solution) => Result.succeed(solution)), ...Record.fromIterableWith(failures, ({ file, message }) => [file, Result.fail(new Cause.UnknownError(file, message))]) };
                }),
            });
            const [held, refused] = Array.partition(answered, ([file, answer]) => Result.mapBoth(answer, { onFailure: (error) => [file, error] as const, onSuccess: (stated) => [file, stated] as const }));
            const [solutions, projects] = Array.partition(held, ([file, answer]) => ('members' in answer ? Result.succeed([file, answer] as const) : Result.fail(answer)));
            const errors = new Map(refused);
            const environment = environmentOf(held.flatMap(([, { lookups }]) => lookups.variables));
            return {
                stamp: (answer: typeof Answer.Type, file: string, { files: read = [], listings = [], installed = [] }: Partial<Record.ReadonlyRecord<'files' | 'listings' | 'installed', readonly string[]>> = {}) => {
                    const own = track(answer, file);
                    return { ...own, sources: [...own.sources, ...read.map(escapeGlob)], listings: [...own.listings, ...listings.map(escapeGlob)], installed: [...own.installed, ...installed], environment };
                },
                solutions: Record.fromEntries(solutions),
                nodes: projects.map((node) => ({ ...node, limits: Record.fromEntries(node.declared.filter(({ platforms }) => platforms.length > 0).map(({ configuration, platforms }) => [configuration.toLowerCase(), platforms] as const)) })),
                refuse: (file: string) => Effect.fail(errors.get(file) ?? NxError.of({ _tag: 'Missing', expected: file }, 'MSBuild')),
            };
        });
        return Effect.flatMap(Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds)), (duration) =>
            Effect.timeoutOrElse(evaluated, { duration, orElse: () => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(duration)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, 'MSBuild') }),
        );
    },
    version: {
        decode: decodeVersion,
        read: ({ manifest }: { readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }) => Effect.succeed(manifest.version),
        write: ({ text, manifest: { start, end } }: { readonly text: string; readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }, version: string) => Effect.succeed(`${text.slice(0, start)}${version}${text.slice(end)}`),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
