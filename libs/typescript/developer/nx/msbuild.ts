import { basename, dirname, format, join, parse, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { FileLock, hashFile, isCI } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Duration, Effect, FileSystem, Match, Option, Result, Schema, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';
import which from 'which';
import { NxWorkspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGED = fileURLToPath(import.meta.resolve('#/msbuild/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
const SOURCES = '{*.csproj,**/*.cs,packages.lock.json}';
const SETTINGS = '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}';
const ENVIRONMENT = { DOTNET_EnableDiagnostics_IPC: '0' } as const;
const START_TAG = /^<(?:[^"'>]|"[^"]*"|'[^']*')*>/v;
const VERSION_BODY = /^(?:<!--[\s\S]*?-->|[^<])*?(?=<\/Version\s*>)/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const owned = (files: readonly string[]) => files.map(normalizePath).filter((file) => !file.startsWith('obj/') && !file.startsWith('bin/'));

const computeDigest = Effect.fnUntraced(function* (projectDir: string) {
    const fs = yield* FileSystem.FileSystem;
    const own = owned(yield* fs.glob(SOURCES, { root: projectDir })).toSorted();
    const { stdout } = yield* run(['dotnet', '--version'], { cwd: projectDir, env: { DOTNET_EnableDiagnostics: '0' } });
    return hashArray([String.trim(stdout), ...own.map((file) => hashFile(join(projectDir, file)) ?? '')]);
});

const publishEditable = Effect.fnUntraced(function* (cwd: string) {
    const fs = yield* FileSystem.FileSystem;
    const store = NxWorkspace.dataDirectory(cwd, 'dotnet-analyzer');
    const digest = yield* computeDigest(dirname(PROJECT));
    const published = join(store, digest);
    const entry = join(published, basename(PACKAGED));
    yield* fs.makeDirectory(store, { recursive: true });
    yield* Effect.acquireRelease(
        Effect.sync(() => new FileLock(join(store, '.lock'))).pipe(
            Effect.tap((lock) =>
                lock.tryLock()
                    ? Effect.void
                    : Effect.repeat(
                          Effect.promise(() => lock.wait()),
                          { until: () => lock.tryLock() },
                      ),
            ),
        ),
        (lock) => Effect.sync(() => lock.unlock()),
    ).pipe(
        Effect.andThen(fs.exists(entry)),
        Effect.flatMap((present) =>
            present
                ? Effect.void
                : fs.makeTempDirectoryScoped({ directory: store, prefix: '.stage-' }).pipe(
                      Effect.tap((stage) =>
                          run(['dotnet', 'publish', PROJECT, '--output', join(stage, digest), `-property:ArtifactsPath=${join(stage, 'artifacts')}`, '-property:RunAnalyzers=false'], { cwd, env: { DOTNET_EnableDiagnostics: '0' } }).pipe(
                              Effect.flatMap(({ subject, stdout, stderr }) =>
                                  fs.exists(join(stage, digest, basename(PACKAGED))).pipe(
                                      Effect.filterOrFail(
                                          (written) => written,
                                          () => new Cause.UnknownError(undefined, `${subject} wrote no ${basename(PACKAGED)} into ${join(stage, digest)}\n${stdout}${stderr}`),
                                      ),
                                  ),
                              ),
                          ),
                      ),
                      Effect.flatMap((stage) => fs.rename(join(stage, digest), published)),
                      Effect.andThen(NxWorkspace.list(store)),
                      Effect.flatMap((entries) => Effect.forEach(entries, (held) => (held === digest || held.startsWith('.') ? Effect.void : fs.remove(join(store, held), { recursive: true })), { discard: true })),
                  ),
        ),
        Effect.scoped,
    );
    return entry;
});

const evaluate = Effect.fnUntraced(function* (workspaceRoot: string, files: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const [dotnet, packaged, editable] = yield* Effect.all([Effect.tryPromise({ try: () => which('dotnet', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate dotnet on PATH') }), fs.exists(PACKAGED), fs.exists(PROJECT)], { concurrency: 'unbounded' });
    const folder = NxWorkspace.relativize(workspaceRoot, dirname(PROJECT));
    const contained = editable && NxWorkspace.isContained(folder);
    return yield* Result.fromNullishOr(dotnet, () => 'dotnet absent').pipe(
        Result.filterOrFail(
            () => editable || packaged,
            () => `${NxWorkspace.relativize(workspaceRoot, PACKAGED)} absent`,
        ),
        Result.match({
            onFailure: (reason) => Effect.succeed(Result.fail(reason)),
            onSuccess: Effect.fnUntraced(function* (host) {
                const [analyzer, outside, real] = yield* Effect.all([editable ? publishEditable(workspaceRoot) : Effect.succeed(PACKAGED), editable && !contained ? fs.glob(SOURCES, { root: dirname(PROJECT) }) : Effect.succeed(Array.empty<string>()), Effect.orElseSucceed(fs.realPath(host), () => host)], {
                    concurrency: 'unbounded',
                });
                const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
                const { stdout } = yield* run(['dotnet', analyzer, workspaceRoot], { cwd: workspaceRoot, env: ENVIRONMENT, stdin: Stream.encodeText(Stream.make(files.join('\n'))), within: limit }).pipe(
                    Effect.catchTag('TimeoutError', (error) => new Cause.UnknownError(error, `${error.message}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds`)),
                );
                return Result.succeed({ analyzer, stdout, installed: [real, ...(editable ? [] : [analyzer]), ...owned(outside).map((file) => resolve(dirname(PROJECT), file))], sources: contained ? [posix.join(escapeGlob(folder), SOURCES)] : [] });
            }),
        }),
    );
});

const decodeVersion = Effect.fnUntraced(function* ({ text, file }: { readonly text: string; readonly file: string }) {
    return yield* Stream.make(text).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ positions: true })),
        Stream.runFold(
            () => ({ stack: Array.empty<string>(), open: Option.none<readonly [Xml.StartElement, string]>(), found: Option.none<readonly [Xml.StartElement, string]>() }),
            (state, event) =>
                Match.value(event).pipe(
                    Match.tag('StartElement', (start) => ({ ...state, stack: [...state.stack, start.name], open: state.stack.length === 2 && state.stack[1] === 'PropertyGroup' && start.name === 'Version' ? Option.some([start, ''] as const) : state.open })),
                    Match.tag('Text', (chunk) => ({ ...state, open: Option.map(state.open, ([start, value]) => [start, `${value}${chunk.text}`] as const) })),
                    Match.tag('EndElement', () => ({ stack: state.stack.slice(0, -1), open: state.stack.length === 3 ? Option.none() : state.open, found: Option.filter(state.open, ([, value]) => state.stack.length === 3 && String.isNonEmpty(value.trim())).pipe(Option.orElse(() => state.found)) })),
                    Match.orElse(() => state),
                ),
        ),
        Effect.flatMap(({ found }) =>
            found.pipe(
                Effect.fromOption,
                Effect.mapError(() => new Cause.NoSuchElementError(`${file}: no Version property in a PropertyGroup`)),
            ),
        ),
        Effect.flatMap(([{ line = 0, column = 0 }, value]) =>
            Option.fromNullishOr([Number(text.startsWith('\uFEFF')), ...Array.fromIterable(text.matchAll(/\r\n|\r|\n/gv)).map((match) => match.index + match[0].length)][line - 1]).pipe(
                Option.map((lineStart) => lineStart + column - 1),
                Option.flatMap((tag) => Option.fromNullishOr(START_TAG.exec(text.slice(tag))?.[0]).pipe(Option.map((opening) => tag + opening.length))),
                Option.flatMap((body) => Option.fromNullishOr(VERSION_BODY.exec(text.slice(body))?.[0]).pipe(Option.map((inner) => [text.slice(0, body), value.trim(), text.slice(body + inner.length)] as const))),
                Effect.fromOption,
                Effect.mapError(() => new Cause.NoSuchElementError(`${file}: no closing Version tag in PropertyGroup`)),
            ),
        ),
    );
});

const readVersion = ({ manifest: [, version] }: { readonly manifest: readonly [string, string, string] }) => Effect.succeed(version);
const writeVersion = ({ manifest: [before, , after] }: { readonly manifest: readonly [string, string, string] }, version: string) => Effect.succeed(`${before}${version}${after}`);

// --- [COMPOSITION] ---------------------------------------------------------------------

const MSBuild = Object.assign((cwd: string) => FileSystem.FileSystem.use((fs) => fs.exists(PROJECT)).pipe(Effect.flatMap((editable) => (editable ? publishEditable(cwd) : Effect.succeed(PACKAGED)))), {
    packaged: PACKAGED,
    settings: SETTINGS,
    environment: ENVIRONMENT,
    evaluate,
    decodeVersion,
    readVersion,
    writeVersion,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
