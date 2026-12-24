import { posix, relative, resolve } from 'node:path';
import { type CreateNodesContext, escapeGlob, normalizePath } from '@nx/devkit';
import { globWithWorkspaceContext, isCI } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Duration, Effect, Filter, Match, Option, Record, Schema, SchemaGetter, Stream, String, Struct, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'published', 'documents'], Schema.Array(Schema.String)) });
const Report = Schema.fromJsonString(
    Schema.Struct({
        nodes: Schema.Array(
            Schema.Struct({
                ...Struct.Record(['file', 'name', 'language', 'platform', 'targetExt', 'testResults', 'artifacts', 'artifactsName'], Schema.String),
                ...Struct.Record(['test', 'packable', 'publishable', 'portable'], Schema.Boolean),
                ...Struct.Record(['version', 'testHost', 'benchHost'], Schema.NullOr(Schema.String)),
                ...Struct.Record(['inputs', 'testInputs', 'supplied', 'assemblies', 'imports', 'bases', 'locks', 'restored', 'nativeAssets', 'testPackages', 'environment', 'runtime', 'externalPaths', 'checks'], Schema.Array(Schema.String)),
                ...Struct.Record(
                    ['platforms', 'nativeRuntimes'],
                    Schema.Array(Schema.String).pipe(Schema.decodeTo(Schema.Array(NxWorkspace.Platform), { decode: SchemaGetter.transform((values: readonly string[]) => Array.dedupe(Array.filterMap(values, Filter.fromPredicateOption(NxWorkspace.platform)))), encode: SchemaGetter.passthroughSubtype() })),
                ),
                projectType: Schema.Literals(['application', 'library']),
                benchmarks: Schema.Array(Schema.Struct({ ...Struct.Record(['configuration', 'framework', 'platform', 'suite'], Schema.String), arguments: Schema.Array(Schema.String) })),
                evaluated: Mode,
                declared: Schema.Array(Mode),
                implicit: Schema.Array(Schema.Struct({ name: Schema.String, ...Struct.Record(['linked', 'copied'], Schema.Boolean) })),
                references: Schema.Array(Schema.Struct({ ...Struct.Record(['root', 'declared'], Schema.String), ...Struct.Record(['linked', 'copied', 'namedOutput'], Schema.Boolean) })),
                packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
                releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
            }),
        ),
        solutions: Schema.Record(Schema.String, Schema.Struct(Struct.Record(['members', 'inputs', 'upgrade', 'configurations'], Schema.Array(Schema.String)))),
        failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
        ...Struct.Record(['probed', 'variables'], Schema.Array(Schema.String)),
    }),
);

// --- [VALUES] --------------------------------------------------------------------------

const evaluations = new WeakMap<CreateNodesContext['nxJsonConfiguration'], Map<string, ReturnType<typeof analyze>>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyze = Effect.fnUntraced(function* (workspaceRoot: string, files: readonly string[]) {
    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const { analyzer, stdout } = yield* MsbuildAnalyzer.locate(workspaceRoot).pipe(
        Effect.flatMap((located) => run([located.dotnet, located.binary, workspaceRoot], { cwd: workspaceRoot, env: MsbuildAnalyzer.environment, stdin: Stream.encodeText(Stream.make(files.join('\n'))) }).pipe(Effect.map((ran) => ({ analyzer: located, stdout: ran.stdout })))),
        Effect.timeoutOrElse({ duration: limit, orElse: () => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, 'MSBuild') }),
    );
    const decoded = yield* NxWorkspace.decode(Report, NxWorkspace.relativize(workspaceRoot, analyzer.binary))(stdout);
    const probed = Array.dedupe(decoded.probed.map((at) => NxWorkspace.relativize(workspaceRoot, at)).filter((at) => NxWorkspace.isContained(at) && at !== '.'));
    const candidates = Array.dedupe([...probed, ...decoded.nodes.flatMap(({ inputs, testInputs, supplied }) => [...inputs, ...testInputs, ...supplied]), ...Record.values(decoded.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])]);
    const tracked = new Set(yield* Array.match(candidates, { onEmpty: () => Effect.succeed(Array.empty<string>()), onNonEmpty: (globs) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, globs.map(escapeGlob))) }));
    const track = (listed: readonly string[]) => listed.filter((at) => tracked.has(at));
    return { ...decoded, nodes: decoded.nodes.map(Struct.evolve({ inputs: track, testInputs: track, supplied: track })), solutions: Record.map(decoded.solutions, Struct.evolve({ inputs: track, upgrade: track })), probed: probed.filter((at) => !tracked.has(at)), analyzer };
});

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
    evaluate: Effect.fnUntraced(function* ({ workspaceRoot, nxJsonConfiguration }: CreateNodesContext, matched: Array.NonEmptyReadonlyArray<string>) {
        const held = evaluations.getOrInsertComputed(nxJsonConfiguration, () => new Map());
        const keys = Array.map(matched, (file) => ({ file, key: resolve(workspaceRoot, file) }));
        const own: ReturnType<typeof analyze> = yield* Effect.suspend(() => {
            const claimed = keys.filter(({ key }) => held.get(key) === own);
            return analyze(workspaceRoot, claimed.map(Struct.get('file'))).pipe(Effect.tapCause(() => Effect.forEach(claimed, ({ key }) => Effect.sync(() => held.delete(key)))));
        }).pipe(Effect.cached);
        const parts = yield* Effect.all(Array.dedupe(Array.map(keys, ({ key }) => held.getOrInsert(key, own))), { concurrency: 'unbounded' });
        const { analyzer } = Array.headNonEmpty(parts);
        const probed = Array.dedupe(parts.flatMap(Struct.get('probed')));
        const variables = Array.dedupe(parts.flatMap(Struct.get('variables')).map(String.toUpperCase));
        const failures = new Map(parts.flatMap(Struct.get('failures')).map(({ file, message }) => [file, message] as const));
        return {
            nodes: Array.dedupeWith(parts.flatMap(Struct.get('nodes')), (left, right) => left.file === right.file),
            solutions: Record.fromEntries(parts.flatMap(({ solutions }) => Record.toEntries(solutions))),
            refuse: (file: string) => UndefinedOr.match(failures.get(file), { onUndefined: () => NxError.of({ _tag: 'Missing', expected: file }, 'MSBuild'), onDefined: (message) => new Cause.UnknownError(file, message) }),
            stamp: (root: string, { files, installed = [] }: { readonly files: readonly string[]; readonly installed?: readonly string[] }) => {
                const ancestors = new Set(NxWorkspace.ancestorsOrSelf(root));
                return {
                    sources: Array.dedupe([...MsbuildAnalyzer.settings(root), ...[...files, ...probed.filter((at) => NxWorkspace.isContained(posix.relative(root, at)) || ancestors.has(posix.dirname(at)))].map(escapeGlob), ...analyzer.sources]),
                    installed: Array.dedupe([...analyzer.installed, ...installed]),
                    executables: ['dotnet'],
                    environment: ['DOTNET_ROOT', ...MsbuildAnalyzer.variables, ...variables.map((ignoreCase) => ({ ignoreCase }))],
                };
            },
            upgrade: (root: string, solution: string, workloads?: string) => {
                const apply = ['dotnet', normalizePath(relative(resolve(workspaceRoot, root), analyzer.binary)), 'upgrade', solution, ...(workloads === undefined ? [] : ['--workloads', posix.relative(root, workloads)])] as const;
                return { apply, preview: [...apply, '--dry-run'] as const, env: MsbuildAnalyzer.environment };
            },
        };
    }),
    version: {
        decode: decodeVersion,
        read: ({ manifest }: { readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }) => Effect.succeed(manifest.version),
        write: ({ text, manifest: { start, end } }: { readonly text: string; readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }, version: string) => Effect.succeed(`${text.slice(0, start)}${version}${text.slice(end)}`),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
