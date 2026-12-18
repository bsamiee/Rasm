import { basename, dirname, format, join, parse, posix, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { FileLock, globWithWorkspaceContext, hashFile, isCI } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Config, Duration, Effect, FileSystem, Function, Match, Option, Result, Schema, SemVer, Stream, String, Struct } from 'effect';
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
const Analysis = Schema.Struct({
    nodes: Schema.Array(
        Schema.Struct({
            ...Struct.Record(['file', 'name', 'language', 'platform', 'targetExt', 'assetsFile', 'testResults', 'artifacts', 'artifactsName'], Schema.String),
            ...Struct.Record(['test', 'packable', 'publishable'], Schema.Boolean),
            ...Struct.Record(['version', 'testHost', 'benchHost'], Schema.NullOr(Schema.String)),
            ...Struct.Record(['frameworks', 'inputs', 'testInputs', 'imports', 'bases', 'locks', 'restored', 'platforms', 'implicit', 'testPackages', 'environment', 'runtime', 'checks'], Schema.Array(Schema.String)),
            projectType: Schema.Literals(['application', 'library']),
            benchmarks: Schema.Array(Schema.Struct({ ...Struct.Record(['configuration', 'framework', 'platform', 'suite'], Schema.String), arguments: Schema.Array(Schema.String) })),
            evaluated: Mode,
            declared: Schema.Array(Mode),
            references: Schema.Array(Schema.Struct({ root: Schema.String, declared: Schema.String, linked: Schema.Boolean, namedOutput: Schema.Boolean })),
            packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
            releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
        }),
    ),
    solutions: Schema.Record(Schema.String, Schema.Struct({ ...Struct.Record(['members', 'inputs', 'upgrade'], Schema.Array(Schema.String)), compilers: Schema.Array(Schema.Struct(Struct.Record(['server', 'cache'], Schema.String))) })),
    failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
    ...Struct.Record(['probed', 'variables'], Schema.Array(Schema.String)),
});
const Report = Schema.fromJsonString(Analysis);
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
    const project = dirname(PROJECT);
    const folder = NxWorkspace.relativize(workspaceRoot, project);
    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const expired = (subject: string) => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, NxWorkspace.relativize(workspaceRoot, subject));
    const [host, sources] = yield* Effect.all([Effect.orElseSucceed(fs.realPath(dotnet), () => dotnet), editable ? fs.glob([SOURCES, '!{bin,obj}/**'], { root: project }) : Effect.succeed(Array.empty<string>())], { concurrency: 'unbounded' });
    const dll = editable
        ? yield* run(['dotnet', '--version'], { cwd: project, env: ENVIRONMENT, within: limit }).pipe(
              Effect.catchTag('TimeoutError', () => expired(PROJECT)),
              Effect.flatMap(({ subject, stdout }) => NxWorkspace.decode(Schema.SemVerFromString, subject)(String.trim(stdout))),
              Effect.map((sdk) => ({ store: join(dirname(PACKAGED), 'editable', SemVer.format(sdk)), digest: hashArray(sources.map((file) => hashFile(join(project, file)) ?? '')) })),
              Effect.tap(({ store }) => fs.makeDirectory(store, { recursive: true })),
              Effect.tap(({ store, digest }) =>
                  Effect.acquireRelease(Effect.sync(() => new FileLock(join(store, '.lock'))), (lock) => Effect.when(Effect.sync(() => lock.unlock()), Effect.sync(() => lock.locked))).pipe(
                      Effect.tap((lock) =>
                          Effect.promise(() => lock.wait()).pipe(
                              Effect.map(() => lock.tryLock()),
                              Effect.repeat({ until: (taken) => taken }),
                              Effect.timeoutOrElse({ duration: limit, orElse: () => expired(join(store, '.lock')) }),
                          ),
                      ),
                      Effect.andThen(fs.exists(join(store, digest, basename(PACKAGED)))),
                      Effect.flatMap((present) =>
                          present
                              ? Effect.void
                              : fs.makeTempDirectoryScoped({ directory: store, prefix: '.stage-' }).pipe(
                                    Effect.tap((stage) =>
                                        run(['dotnet', 'publish', PROJECT, '--output', join(stage, digest), '--disable-build-servers', `-property:ArtifactsPath=${join(stage, 'artifacts')}`, '-property:RunAnalyzers=false'], { cwd: project, env: ENVIRONMENT, within: limit }).pipe(
                                            Effect.catchTag('TimeoutError', () => expired(PROJECT)),
                                            Effect.flatMap(({ subject, stdout, stderr }) => fs.exists(join(stage, digest, basename(PACKAGED))).pipe(Effect.filterOrFail(Function.identity, () => NxError.of({ _tag: 'Missing', expected: basename(PACKAGED) }, subject, `${stdout}${stderr}`)))),
                                        ),
                                    ),
                                    Effect.flatMap((stage) => fs.rename(join(stage, digest), join(store, digest))),
                                    Effect.andThen(NxWorkspace.list(store)),
                                    Effect.flatMap((entries) => Effect.forEach(entries.filter((held) => held !== digest && !held.startsWith('.')), (held) => fs.remove(join(store, held), { recursive: true }), { discard: true })),
                                ),
                      ),
                      Effect.scoped,
                  ),
              ),
              Effect.map(({ store, digest }) => join(store, digest, basename(PACKAGED))),
          )
        : PACKAGED;
    return {
        dll,
        limit,
        expired,
        identity: editable && NxWorkspace.isContained(folder) ? { sources: [posix.join(escapeGlob(folder), SOURCES)], installed: [host] } : { sources: Array.empty<string>(), installed: [host, ...(editable ? sources.map((file) => join(project, file)) : [PACKAGED])] },
    };
});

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
                        last: state.path.length === 3 ? state.open.pipe(Option.filter(({ value }) => String.isNonEmpty(value.trim())), Option.orElse(() => state.last)) : state.last,
                    })),
                    Match.orElse(() => state),
                ),
        ),
        Effect.flatMap(({ last }) =>
            last.pipe(
                Option.flatMap(({ start, value }) =>
                    Option.all([Option.fromNullishOr(start.line), Option.fromNullishOr(start.column)]).pipe(
                        Option.flatMap(([line, column]) => Option.fromNullishOr([Number(text.startsWith('\uFEFF')), ...text.matchAll(/\r\n?|\n/gv).take(line - 1).map((ending) => ending.index + ending[0].length)][line - 1]).pipe(Option.map((lineStart) => lineStart + column - 1))),
                        Option.flatMap((tag) => Option.fromNullishOr(VERSION.exec(text.slice(tag))?.indices?.groups?.['body']).pipe(Option.map(([from, to]) => ({ version: value.trim(), start: tag + from, end: tag + to })))),
                    ),
                ),
                Effect.fromOption(() => NxError.of({ _tag: 'Missing', expected: 'Version in a PropertyGroup' }, file)),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const MSBuild = {
    evaluate: Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
        const located = yield* locate(workspaceRoot);
        const { report, absent, dll, identity } = yield* Result.match(located, {
            onFailure: (error) => Effect.succeed({ report: Analysis.make({ nodes: [], solutions: {}, failures: [], probed: [], variables: [] }), absent: Option.some(error), dll: PACKAGED, identity: { sources: Array.empty<string>(), installed: [PACKAGED] } }),
            onSuccess: Effect.fnUntraced(function* (found) {
                const launched = yield* launch(workspaceRoot, found);
                const decoded = yield* run(['dotnet', launched.dll, workspaceRoot], { cwd: workspaceRoot, env: ENVIRONMENT, stdin: Stream.encodeText(Stream.make(matched.join('\n'))), within: launched.limit }).pipe(
                    Effect.catchTag('TimeoutError', () => launched.expired(launched.dll)),
                    Effect.flatMap(({ stdout }) => NxWorkspace.decode(Report, NxWorkspace.relativize(workspaceRoot, launched.dll))(stdout)),
                );
                return { ...launched, report: decoded, absent: Option.none<NxError>() };
            }),
        });
        const probed = Array.dedupe(report.probed.map((at) => NxWorkspace.relativize(workspaceRoot, at)).filter((at) => NxWorkspace.isContained(at) && at !== '.'));
        const present = new Set(yield* Array.match(probed, { onEmpty: () => Effect.succeed(Array.empty<string>()), onNonEmpty: (globs) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, globs.map(escapeGlob))) }));
        const unseen = probed.filter((at) => !present.has(at));
        return {
            report,
            absent,
            stamp: (root: string, { files, installed = [], environment = [] }: { readonly files: readonly string[]; readonly installed?: readonly string[]; readonly environment?: readonly string[] }) => ({
                sources: Array.dedupe([
                    ...NxWorkspace.ancestorsOrSelf(root).map((at) => posix.join(escapeGlob(at), '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}')),
                    ...[...files, ...unseen.filter((at) => NxWorkspace.isContained(posix.relative(root, at)) || NxWorkspace.ancestorsOrSelf(root).includes(posix.dirname(at)))].map(escapeGlob),
                    ...identity.sources,
                ]),
                installed: Array.dedupe([...identity.installed, ...installed]),
                executables: ['dotnet'],
                environment: Array.dedupe(['DOTNET_ROOT', ...report.variables, ...environment]),
            }),
            upgrade: (root: string, solution: string, workloads: Option.Option<string>) => {
                const apply = ['dotnet', normalizePath(relative(resolve(workspaceRoot, root), dll)), 'upgrade', solution, ...Option.match(workloads, { onNone: Array.empty<string>, onSome: (at) => ['--workloads', posix.relative(root, at)] })] as const;
                return { apply, preview: [...apply, '--dry-run'] as const, env: ENVIRONMENT };
            },
        };
    }),
    results: Effect.fnUntraced(function* (workspaceRoot: string) {
        const { dll } = yield* locate(workspaceRoot).pipe(
            Effect.flatMap(Effect.fromResult),
            Effect.flatMap((found) => launch(workspaceRoot, found)),
        );
        const decode = NxWorkspace.decode(Outcomes, NxWorkspace.relativize(workspaceRoot, dll));
        return (log: string) => run(['dotnet', dll, 'results', workspaceRoot, log], { cwd: workspaceRoot, env: ENVIRONMENT }).pipe(Effect.flatMap(({ stdout }) => decode(stdout)));
    }),
    version: {
        decode: decodeVersion,
        read: ({ manifest }: { readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }) => Effect.succeed(manifest.version),
        write: ({ text, manifest: { start, end } }: { readonly text: string; readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }, version: string) => Effect.succeed(`${text.slice(0, start)}${version}${text.slice(end)}`),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
