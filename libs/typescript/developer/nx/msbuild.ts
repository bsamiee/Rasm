import { basename, dirname, format, join, parse, posix, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { FileLock, globWithWorkspaceContext, hashFile, isCI } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Clock, Config, Duration, Effect, FileSystem, Function, Match, Option, Record, Result, Schema, SchemaGetter, SemVer, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import which from 'which';
import { NxError } from '#/errors';
import { NxWorkspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGED = fileURLToPath(import.meta.resolve('#/msbuild/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
const SOURCES = '{*.csproj,**/*.cs,packages.lock.json}';
const ENVIRONMENT = { DOTNET_EnableDiagnostics_IPC: '0' } as const;
const VERSION = /^<Version\b(?:[^"'>]|"[^"]*"|'[^']*')*>(?<body>(?:<!--[\s\S]*?-->|[^<])*?)<\/Version\s*>/dv;

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'published', 'documents', 'testFrameworks'], Schema.Array(Schema.String)) });
const Report = Schema.fromJsonString(
    Schema.Struct({
        nodes: Schema.Array(
            Schema.Struct({
                ...Struct.Record(['file', 'name', 'language', 'platform', 'targetExt', 'assetsFile', 'testResults', 'artifacts', 'artifactsName'], Schema.String),
                ...Struct.Record(['test', 'packable', 'publishable'], Schema.Boolean),
                ...Struct.Record(['version', 'testHost', 'benchHost'], Schema.NullOr(Schema.String)),
                ...Struct.Record(['frameworks', 'inputs', 'testInputs', 'imports', 'bases', 'locks', 'restored', 'implicit', 'testPackages', 'environment', 'runtime', 'checks'], Schema.Array(Schema.String)),
                platforms: Schema.Array(Schema.String).pipe(
                    Schema.decodeTo(Schema.Array(NxWorkspace.Platform), {
                        decode: SchemaGetter.transform((values: readonly string[]) => Option.all(values.map(NxWorkspace.platform)).pipe(Option.match({ onNone: Array.empty<typeof NxWorkspace.Platform.Type>, onSome: Array.dedupe }))),
                        encode: SchemaGetter.passthroughSubtype(),
                    }),
                ),
                projectType: Schema.Literals(['application', 'library']),
                benchmarks: Schema.Array(Schema.Struct({ ...Struct.Record(['configuration', 'framework', 'platform', 'suite'], Schema.String), arguments: Schema.Array(Schema.String) })),
                evaluated: Mode,
                declared: Schema.Array(Mode),
                references: Schema.Array(Schema.Struct({ root: Schema.String, declared: Schema.String, linked: Schema.Boolean, namedOutput: Schema.Boolean })),
                packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
                releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
            }),
        ),
        solutions: Schema.Record(Schema.String, Schema.Struct(Struct.Record(['members', 'inputs', 'upgrade'], Schema.Array(Schema.String)))),
        failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
        ...Struct.Record(['probed', 'variables'], Schema.Array(Schema.String)),
    }),
);
const Outcomes = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite })), batchErrors: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = Effect.fnUntraced(function* (workspaceRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const [host, packaged, editable] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(PACKAGED), fs.exists(PROJECT)], { concurrency: 'unbounded' });
    return Result.fromNullishOr(host, () => NxError.of({ _tag: 'Missing', expected: 'dotnet' }, 'MSBuild')).pipe(
        Result.flatMap((dotnet) => (editable || packaged ? Result.succeed({ dotnet, editable }) : Result.fail(NxError.of({ _tag: 'Missing', expected: NxWorkspace.relativize(workspaceRoot, PACKAGED) }, 'MSBuild')))),
    );
});

const launch = Effect.fnUntraced(function* (workspaceRoot: string, { dotnet, editable }: { readonly dotnet: string; readonly editable: boolean }) {
    const fs = yield* FileSystem.FileSystem;
    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const deadline = (yield* Clock.monotonicTimeNanos) + Duration.toNanosUnsafe(limit);
    const expired = (subject: string) => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, NxWorkspace.relativize(workspaceRoot, subject));
    const remaining = (subject: string) =>
        Clock.monotonicTimeNanos.pipe(
            Effect.map((now) => deadline - now),
            Effect.filterOrFail(
                (left) => left > 0n,
                () => expired(subject),
            ),
            Effect.map(Duration.nanos),
        );
    const invoke = (args: readonly string[], options: Parameters<typeof run>[1], subject: string, within: Effect.Effect<Duration.Duration, NxError> = remaining(subject)) =>
        within.pipe(
            Effect.flatMap((left) => run([dotnet, ...args], { env: ENVIRONMENT, ...options, within: left })),
            Effect.catchTag('TimeoutError', () => expired(subject)),
        );
    const host = yield* fs.realPath(dotnet).pipe(Effect.orElseSucceed(() => dotnet));
    const { dll, identity } = yield* editable
        ? Effect.gen(function* () {
              const project = dirname(PROJECT);
              const folder = NxWorkspace.relativize(workspaceRoot, project);
              const name = basename(PACKAGED);
              const [sources, version] = yield* Effect.all([fs.glob([SOURCES, '!{bin,obj,dist}/**'], { root: project }), invoke(['--version'], { cwd: project }, PROJECT)], { concurrency: 'unbounded' });
              const sdk = yield* NxWorkspace.decode(Schema.SemVerFromString, version.subject)(String.trim(version.stdout));
              const store = join(dirname(PACKAGED), 'editable', SemVer.format(sdk));
              const digest = hashArray(sources.toSorted().flatMap((file) => [file, hashFile(join(project, file)) ?? '']));
              const target = join(store, digest, name);
              const lockPath = join(store, '.lock');
              const absent = fs.exists(target).pipe(Effect.map((present) => !present));
              const locked = Effect.uninterruptibleMask((restore) => {
                  const lock = new FileLock(lockPath);
                  return Effect.sync(() => lock.tryLock()).pipe(
                      Effect.tap((taken) =>
                          taken
                              ? Effect.void
                              : remaining(lockPath).pipe(
                                    Effect.flatMap((left) => restore(Effect.promise(() => lock.waitTimeout(Math.ceil(Duration.toMillis(left)))))),
                                    Effect.filterOrFail(Function.identity, () => expired(lockPath)),
                                ),
                      ),
                      Effect.repeat({ until: (taken) => taken }),
                      Effect.andThen(Effect.addFinalizer(() => Effect.sync(() => lock.unlock()))),
                  );
              });
              const publish = Effect.gen(function* () {
                  const stage = yield* fs.makeTempDirectoryScoped({ directory: store, prefix: '.stage-' });
                  const staged = join(stage, digest);
                  const published = yield* invoke(['publish', PROJECT, '--output', staged, '--artifacts-path', join(store, '.artifacts'), '-property:RunAnalyzers=false'], { cwd: project }, PROJECT);
                  yield* fs.exists(join(staged, name)).pipe(Effect.filterOrFail(Function.identity, () => NxError.of({ _tag: 'Missing', expected: name }, published.subject, `${published.stdout}${published.stderr}`)));
                  yield* fs.rename(staged, dirname(target));
                  yield* Effect.forEach(
                      (yield* NxWorkspace.list(store)).filter((held) => held !== digest && !held.startsWith('.')),
                      (held) => fs.remove(join(store, held), { recursive: true }),
                      { discard: true },
                  );
              });
              yield* locked.pipe(Effect.andThen(publish.pipe(Effect.when(absent))), Effect.scoped, Effect.when(absent));
              return { dll: target, identity: NxWorkspace.isContained(folder) ? { sources: [posix.join(escapeGlob(folder), SOURCES)], installed: [host] } : { sources: Array.empty<string>(), installed: [host, ...sources.map((file) => join(project, file))] } };
          })
        : Effect.succeed({ dll: PACKAGED, identity: { sources: Array.empty<string>(), installed: [host, PACKAGED] } });
    return { dll, limit, invoke, identity };
});

const makeStamp =
    (identity: { readonly sources: readonly string[]; readonly installed: readonly string[] }, unseen: readonly string[] = [], variables: readonly string[] = []) =>
    (root: string, { files, installed = [], environment = [] }: { readonly files: readonly string[]; readonly installed?: readonly string[]; readonly environment?: readonly string[] }) => {
        const ancestors = NxWorkspace.ancestorsOrSelf(root);
        const ancestorSet = new Set(ancestors);
        return {
            sources: Array.dedupe([
                ...ancestors.map((at) => posix.join(escapeGlob(at), '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}')),
                ...[...files, ...unseen.filter((at) => NxWorkspace.isContained(posix.relative(root, at)) || ancestorSet.has(posix.dirname(at)))].map(escapeGlob),
                ...identity.sources,
            ]),
            installed: Array.dedupe([...identity.installed, ...installed]),
            executables: ['dotnet'],
            environment: [...Array.dedupe(['DOTNET_ROOT', ...environment]), ...Array.dedupe(variables.map(String.toUpperCase)).map((ignoreCase) => ({ ignoreCase }))],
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const MSBuild = {
    evaluate: Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
        return yield* Result.match(yield* locate(workspaceRoot), {
            onFailure: (error) => Effect.succeed(Result.fail({ error, stamp: makeStamp({ sources: [], installed: [PACKAGED] }) })),
            onSuccess: Effect.fnUntraced(function* (found) {
                const { dll, invoke, identity } = yield* launch(workspaceRoot, found);
                const decoded = yield* invoke([dll, workspaceRoot], { cwd: workspaceRoot, stdin: Stream.encodeText(Stream.make(matched.join('\n'))) }, dll).pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(Report, NxWorkspace.relativize(workspaceRoot, dll))(stdout)));
                const probed = Array.dedupe(decoded.probed.map((at) => NxWorkspace.relativize(workspaceRoot, at)).filter((at) => NxWorkspace.isContained(at) && at !== '.'));
                const candidates = Array.dedupe([...probed, ...decoded.nodes.flatMap(({ inputs, testInputs }) => [...inputs, ...testInputs]), ...Record.values(decoded.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])]);
                const tracked = new Set(yield* Array.match(candidates, { onEmpty: () => Effect.succeed(Array.empty<string>()), onNonEmpty: (globs) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, globs.map(escapeGlob))) }));
                const track = (files: readonly string[]) => files.filter((at) => tracked.has(at));
                return Result.succeed({
                    report: { ...decoded, nodes: decoded.nodes.map((node) => ({ ...node, inputs: track(node.inputs), testInputs: track(node.testInputs) })), solutions: Record.map(decoded.solutions, (solution) => ({ ...solution, inputs: track(solution.inputs), upgrade: track(solution.upgrade) })) },
                    stamp: makeStamp(
                        identity,
                        probed.filter((at) => !tracked.has(at)),
                        decoded.variables,
                    ),
                    upgrade: (root: string, solution: string, workloads?: string) => {
                        const apply = ['dotnet', normalizePath(relative(resolve(workspaceRoot, root), dll)), 'upgrade', solution, ...(workloads === undefined ? [] : ['--workloads', posix.relative(root, workloads)])] as const;
                        return { apply, preview: [...apply, '--dry-run'] as const, env: ENVIRONMENT };
                    },
                });
            }),
        });
    }),
    results: Effect.fnUntraced(function* (workspaceRoot: string) {
        const found = yield* locate(workspaceRoot).pipe(Effect.flatMap(Effect.fromResult));
        const { dll, limit, invoke } = yield* launch(workspaceRoot, found);
        const decode = NxWorkspace.decode(Outcomes, NxWorkspace.relativize(workspaceRoot, dll));
        return (log: string) => invoke([dll, 'results', workspaceRoot, log], { cwd: workspaceRoot }, dll, Effect.succeed(limit)).pipe(Effect.flatMap(({ stdout }) => decode(stdout)));
    }),
    version: {
        decode: decodeVersion,
        read: ({ manifest }: { readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }) => Effect.succeed(manifest.version),
        write: ({ text, manifest: { start, end } }: { readonly text: string; readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }, version: string) => Effect.succeed(`${text.slice(0, start)}${version}${text.slice(end)}`),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
