import { posix, relative, resolve } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { globWithWorkspaceContext, isCI } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Config, Duration, Effect, Match, Option, Record, Result, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { NxError } from '#/errors';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION = /^<Version\b(?:[^"'>]|"[^"]*"|'[^']*')*>(?<body>(?:<!--[\s\S]*?-->|[^<])*?)<\/Version\s*>/dv;

// --- [TYPES] ---------------------------------------------------------------------------

const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'published', 'documents'], Schema.Array(Schema.String)) });
const Report = Schema.fromJsonString(
    Schema.Struct({
        nodes: Schema.Array(
            Schema.Struct({
                ...Struct.Record(['file', 'name', 'language', 'platform', 'targetExt', 'testResults', 'artifacts', 'artifactsName'], Schema.String),
                ...Struct.Record(['test', 'packable', 'publishable'], Schema.Boolean),
                ...Struct.Record(['version', 'testHost', 'benchHost'], Schema.NullOr(Schema.String)),
                ...Struct.Record(['inputs', 'testInputs', 'supplied', 'assemblies', 'imports', 'bases', 'locks', 'restored', 'nativeAssets', 'testPackages', 'environment', 'runtime', 'checks'], Schema.Array(Schema.String)),
                ...Struct.Record(
                    ['platforms', 'nativeRuntimes'],
                    Schema.Array(Schema.String).pipe(
                        Schema.decodeTo(Schema.Array(NxWorkspace.Platform), {
                            decode: SchemaGetter.transform((values: readonly string[]) => Option.all(values.map(NxWorkspace.platform)).pipe(Option.match({ onNone: Array.empty<typeof NxWorkspace.Platform.Type>, onSome: Array.dedupe }))),
                            encode: SchemaGetter.passthroughSubtype(),
                        }),
                    ),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyze = Effect.fnUntraced(function* (workspaceRoot: string, { dotnet, binary: launched, identity }: Result.Result.Success<Effect.Success<ReturnType<typeof MsbuildAnalyzer.locate>>>, files: readonly string[]) {
    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const { stdout, binary } = yield* launched.pipe(
        Effect.flatMap((at) => run([dotnet, at, workspaceRoot], { cwd: workspaceRoot, env: MsbuildAnalyzer.environment, stdin: Stream.encodeText(Stream.make(files.join('\n'))) }).pipe(Effect.map(({ stdout: text }) => ({ stdout: text, binary: at })))),
        Effect.timeoutOrElse({ duration: limit, orElse: () => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, 'MSBuild') }),
    );
    const decoded = yield* NxWorkspace.decode(Report, NxWorkspace.relativize(workspaceRoot, binary))(stdout);
    const probed = Array.dedupe(decoded.probed.map((at) => NxWorkspace.relativize(workspaceRoot, at)).filter((at) => NxWorkspace.isContained(at) && at !== '.'));
    const candidates = Array.dedupe([...probed, ...decoded.nodes.flatMap(({ inputs, testInputs, supplied }) => [...inputs, ...testInputs, ...supplied]), ...Record.values(decoded.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])]);
    const tracked = new Set(yield* Array.match(candidates, { onEmpty: () => Effect.succeed(Array.empty<string>()), onNonEmpty: (globs) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, globs.map(escapeGlob))) }));
    const track = (listed: readonly string[]) => listed.filter((at) => tracked.has(at));
    return { ...decoded, nodes: decoded.nodes.map(Struct.evolve({ inputs: track, testInputs: track, supplied: track })), solutions: Record.map(decoded.solutions, Struct.evolve({ inputs: track, upgrade: track })), probed: probed.filter((at) => !tracked.has(at)), identity, binary };
});

const makeStamp =
    (identity: { readonly sources: readonly string[]; readonly installed: readonly string[] }, unseen: readonly string[] = [], variables: readonly string[] = []) =>
    (root: string, { files, installed = [], environment = [] }: { readonly files: readonly string[]; readonly installed?: readonly string[]; readonly environment?: readonly string[] }) => {
        const ancestors = NxWorkspace.ancestorsOrSelf(root);
        const ancestorSet = new Set(ancestors);
        return {
            sources: Array.dedupe([
                ...ancestors.map((at) => posix.join(escapeGlob(at), `{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}`)),
                ...[...files, ...unseen.filter((at) => NxWorkspace.isContained(posix.relative(root, at)) || ancestorSet.has(posix.dirname(at)))].map(escapeGlob),
                ...identity.sources,
            ]),
            installed: Array.dedupe([...identity.installed, ...installed]),
            executables: ['dotnet'],
            environment: [...Array.dedupe(['DOTNET_ROOT', ...MsbuildAnalyzer.variables, ...environment]), ...Array.dedupe(variables.map(String.toUpperCase)).map((ignoreCase) => ({ ignoreCase }))],
        };
    };

const decodeVersion = ({ text, file }: { readonly text: string; readonly file: string }) =>
    Stream.make(text).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ positions: true })),
        Stream.runFold(
            () => ({ path: Array.empty<string>(), open: Option.none<{ readonly start: Xml.StartElement; readonly value: string }>(), last: Option.none<{ readonly start: Xml.StartElement; readonly value: string }>() }),
            (state, event) =>
                Match.value(event).pipe(
                    Match.tag('StartElement', (start) => ({ ...state, path: [...state.path, start.name], open: start.name === 'Version' && state.path.length === 2 && state.path[1] === 'PropertyGroup' ? Option.some({ start, value: '' }) : state.open })),
                    Match.tag('Text', ({ text: chunk }) => ({ ...state, open: Option.map(state.open, (held) => ({ ...held, value: `${held.value}${chunk}` })) })),
                    Match.tag('EndElement', () => ({
                        path: state.path.slice(0, -1),
                        open: state.path.length === 3 ? Option.none() : state.open,
                        last:
                            state.path.length === 3
                                ? state.open.pipe(
                                      Option.filter(({ value }) => String.isNonEmpty(value.trim())),
                                      Option.orElse(() => state.last),
                                  )
                                : state.last,
                    })),
                    Match.orElse(() => state),
                ),
        ),
        Effect.flatMap(({ last }) =>
            Option.gen(function* () {
                const { start, value } = yield* last;
                const line = yield* Option.fromUndefinedOr(start.line);
                const column = yield* Option.fromUndefinedOr(start.column);
                const lineStart = yield* line === 1
                    ? Option.some(Number(text.startsWith('\uFEFF')))
                    : Option.fromUndefinedOr(
                          text
                              .matchAll(/\r\n?|\n/gv)
                              .drop(line - 2)
                              .next().value,
                      ).pipe(Option.map((ending) => ending.index + ending[0].length));
                const tag = lineStart + column - 1;
                const [from, to] = yield* Option.fromUndefinedOr(VERSION.exec(text.slice(tag))?.indices?.groups?.['body']);
                return { version: value.trim(), start: tag + from, end: tag + to };
            }).pipe(Effect.fromOption(() => NxError.of({ _tag: 'Missing', expected: 'Version in a PropertyGroup' }, file))),
        ),
    );

const MSBuild = {
    evaluate: Effect.fnUntraced(function* ({ workspaceRoot, evaluations }: { readonly workspaceRoot: string; readonly evaluations: Map<string, ReturnType<typeof analyze>> }, matched: Array.NonEmptyReadonlyArray<string>) {
        return yield* Result.match(yield* MsbuildAnalyzer.locate(workspaceRoot), {
            onFailure: (error) => Effect.succeed(Result.fail({ error, stamp: makeStamp({ sources: [], installed: [MsbuildAnalyzer.packaged] }) })),
            onSuccess: Effect.fnUntraced(function* (found) {
                const own: ReturnType<typeof analyze> = yield* Effect.suspend(() => {
                    const claimed = matched.filter((file) => evaluations.get(file) === own);
                    return analyze(workspaceRoot, found, claimed).pipe(Effect.tapCause(() => Effect.forEach(claimed, (file) => Effect.sync(() => evaluations.delete(file)))));
                }).pipe(Effect.cached);
                const parts = yield* Effect.all(Array.dedupe(Array.map(matched, (file) => evaluations.getOrInsert(file, own))), { concurrency: 'unbounded' });
                const { identity, binary } = Array.headNonEmpty(parts);
                return Result.succeed({
                    report: { nodes: Array.dedupeWith(parts.flatMap(Struct.get('nodes')), (left, right) => left.file === right.file), solutions: Record.fromEntries(parts.flatMap(({ solutions }) => Record.toEntries(solutions))), failures: parts.flatMap(Struct.get('failures')) },
                    stamp: makeStamp(identity, Array.dedupe(parts.flatMap(Struct.get('probed'))), parts.flatMap(Struct.get('variables'))),
                    upgrade: (root: string, solution: string, workloads?: string) => {
                        const apply = ['dotnet', normalizePath(relative(resolve(workspaceRoot, root), binary)), 'upgrade', solution, ...(workloads === undefined ? [] : ['--workloads', posix.relative(root, workloads)])] as const;
                        return { apply, preview: [...apply, '--dry-run'] as const, env: MsbuildAnalyzer.environment };
                    },
                });
            }),
        });
    }),
    version: {
        decode: decodeVersion,
        read: ({ manifest }: { readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }) => Effect.succeed(manifest.version),
        write: ({ text, manifest: { start, end } }: { readonly text: string; readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }, version: string) => Effect.succeed(`${text.slice(0, start)}${version}${text.slice(end)}`),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
