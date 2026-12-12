import { basename, join } from 'node:path';
import { execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { ProcessTree } from '@rasm/process/tree';
import { Array, Effect, FileSystem, Option, Order, Record, Result, Schedule, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { benchmarkDigest } from '#/nx/digest';
import { WorkspaceEnv } from '#/nx/workspace-env';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHOW_PROJECTS = ['show', 'projects', '--json'] as const;
const PREPARE = fileURLToPath(import.meta.resolve('#/nx/prepare'));

// --- [MODELS] --------------------------------------------------------------------------

const ProjectList = Schema.NonEmptyArray(Schema.NonEmptyString).pipe(Schema.fromJsonString);
const CachedGraph = Schema.fromJsonString(Schema.Struct({ nodes: Schema.Record(Schema.NonEmptyString, Schema.Unknown) }));
const DaemonInfo = Schema.fromJsonString(Schema.Struct({ processId: Schema.Int.check(Schema.isGreaterThan(0)) }));

class GraphSession extends Schema.Class<GraphSession, { readonly brand: unique symbol }>('GraphSession')({
    NX_DAEMON: Schema.Literals(['true', 'false']),
    NX_WORKSPACE_DATA_DIRECTORY: Schema.NonEmptyString,
    NX_SOCKET_DIR: Schema.NonEmptyString,
    NX_CACHE_DIRECTORY: Schema.NonEmptyString,
    NX_CACHE_PROJECT_GRAPH: Schema.Literal('true'),
    NX_ISOLATE_PLUGINS: Schema.Literal('true'),
    NX_FORCE_REUSE_CACHED_GRAPH: Schema.Literal('false'),
}) {
    // --- [CONSTRUCTION]

    static readonly open = Effect.fnUntraced(function* (daemon: GraphSession['NX_DAEMON']) {
        const fs = yield* FileSystem.FileSystem;
        const socket = yield* fs.makeTempDirectoryScoped({ prefix: 'nxb-', ...(platform !== 'win32' && { directory: '/tmp' }) });
        const data = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-graph-' });
        const session = GraphSession.make({
            NX_DAEMON: daemon,
            NX_WORKSPACE_DATA_DIRECTORY: join(data, 'workspace'),
            NX_CACHE_DIRECTORY: join(data, 'cache'),
            NX_SOCKET_DIR: socket,
            NX_CACHE_PROJECT_GRAPH: 'true',
            NX_ISOLATE_PLUGINS: 'true',
            NX_FORCE_REUSE_CACHED_GRAPH: 'false',
        });
        return yield* Effect.acquireRelease(Effect.succeed(session), (held) => held.reset().pipe(Effect.orDie));
    });

    // --- [EXECUTION]

    static readonly decodeProjects = (stdout: string) =>
        Schema.decodeEffect(ProjectList)(stdout).pipe(
            Effect.mapError(NxError.from({ _tag: 'Undecodable' }, 'nx show projects')),
            Effect.filterOrFail(
                (projects) => Array.dedupe(projects).length === projects.length,
                () => NxError.of({ _tag: 'Refused', detail: 'duplicate project names' }, 'nx show projects'),
            ),
            Effect.map((projects) => Array.sort(projects, Order.String)),
        );

    static readonly digest = (projects: readonly string[]) => benchmarkDigest(projects.join('\n'));

    static readonly verifyProjects = (expected: readonly string[]) => (stdout: string) =>
        GraphSession.decodeProjects(stdout).pipe(
            Effect.filterOrFail(
                (projects) => Array.makeEquivalence<string>((left, right) => left === right)(projects, expected),
                (projects) => NxError.of({ _tag: 'Mismatch', field: 'project-list', expected: `${expected.length} projects; ${GraphSession.digest(expected)}`, actual: `${projects.length} projects; ${GraphSession.digest(projects)}` }, 'nx show projects'),
            ),
            Effect.map(GraphSession.digest),
        );

    get variables() {
        return Schema.encodeSync(GraphSession)(this);
    }

    showProjects(variables: Record.ReadonlyRecord<string, string> = {}) {
        return run([execPath, WorkspaceEnv.nx, ...SHOW_PROJECTS], { env: WorkspaceEnv.clean({ ...this.variables, ...variables }), extendEnv: false });
    }

    static readonly prepare = Effect.fromResult(platform === 'win32' ? Result.map(CommandLine.join([execPath, PREPARE], { format: 'windows' }), (command) => `"${command}"`) : CommandLine.join([execPath, PREPARE]));

    projectNames() {
        return FileSystem.FileSystem.use((fs) => fs.readFileString(join(this.NX_WORKSPACE_DATA_DIRECTORY, 'project-graph.json'))).pipe(
            Effect.flatMap(Schema.decodeEffect(CachedGraph)),
            Effect.map(({ nodes }) => Array.sort(Record.keys(nodes), Order.String)),
            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'nonempty cached project graph' }, this.NX_WORKSPACE_DATA_DIRECTORY)),
        );
    }

    // --- [DAEMON]

    static readonly daemonAt = (workspaceData: string) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceData, 'd/server-process.json'))).pipe(
            Effect.flatMap(Schema.decodeEffect(DaemonInfo)),
            Effect.map(Struct.get('processId')),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );

    static readonly isWorker = (command: string): boolean => /[\\/]plugin-worker\.[cm]?[jt]s(?:\s|$)/u.test(command);

    daemonPid() {
        return GraphSession.daemonAt(this.NX_WORKSPACE_DATA_DIRECTORY).pipe(
            Effect.flatMap(Effect.fromOption),
            Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'live daemon process' }, this.NX_WORKSPACE_DATA_DIRECTORY)),
            Effect.tap((pid) =>
                ProcessTree.read.pipe(
                    Effect.filterOrFail(
                        (tree) => Option.isSome(tree.get(pid)),
                        () => NxError.of({ _tag: 'Missing', expected: `live daemon PID ${pid}` }, this.NX_WORKSPACE_DATA_DIRECTORY),
                    ),
                ),
            ),
        );
    }

    workers(tree: ProcessTree) {
        return tree.processes.filter(({ command }) => command.includes(basename(this.NX_SOCKET_DIR)) && GraphSession.isWorker(command));
    }

    reset() {
        return Effect.gen({ self: this }, function* () {
            const daemon = yield* GraphSession.daemonAt(this.NX_WORKSPACE_DATA_DIRECTORY);
            const before = yield* ProcessTree.read;
            const workers = this.workers(before);
            if (Option.isSome(daemon)) {
                yield* run([execPath, WorkspaceEnv.nx, 'reset', '--onlyDaemon'], { env: WorkspaceEnv.clean({ ...this.variables, NX_DAEMON: 'true' }), extendEnv: false });
            }
            const pids = new Set([...workers.map(Struct.get('pid')), ...Option.toArray(daemon)]);
            return yield* ProcessTree.read.pipe(
                Effect.map((tree) => tree.processes.filter(({ pid }) => pids.has(pid)).concat(this.workers(tree).filter(({ pid }) => !pids.has(pid)))),
                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (remaining) => NxError.of({ _tag: 'Refused', detail: `Nx daemon/worker processes survived scoped reset: ${remaining.map(({ pid, command }) => `${pid}: ${command}`).join(', ')}` }, this.NX_SOCKET_DIR)),
                Effect.retry(Schedule.max([Schedule.spaced('100 millis'), Schedule.recurs(50)])),
                Effect.map((remaining) => ({ workers: workers.length, zombies: remaining.length })),
            );
        });
    }

    clear() {
        return this.reset().pipe(Effect.andThen(FileSystem.FileSystem.use((fs) => fs.remove(this.NX_WORKSPACE_DATA_DIRECTORY, { recursive: true, force: true }))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { GraphSession };
