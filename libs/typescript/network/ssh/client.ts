import { make as listen } from '@effect/platform-node/NodeSocketServer';
import { ExitError } from '@rasm/process/error';
import { run } from '@rasm/process/run';
import { spawn } from '@rasm/process/spawn';
import { Array, Cache, Context, Duration, Effect, Exit, FileSystem, Layer, Match, Option, Path, Predicate, Record, Schema, Scope, Stream, String } from 'effect';
import { Host as Address, NetAddress } from 'effect/net';
import { type ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import type { Forward } from '#/forward';
import { Host } from '#/host';
import { Mux } from '#/mux';

// --- [CONSTANTS] -----------------------------------------------------------------------

const posixEnv = { SHELL: undefined };

// --- [SERVICES] ------------------------------------------------------------------------

class Ssh extends Context.Service<Ssh>()('@rasm/ssh/client/Ssh', {
    make: Effect.fnUntraced(function* (folder: string) {
        const [spawner, fs, path, root] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem, Path.Path, Schema.decodeEffect(Host.fields.identity.cases.Key.fields.file)(folder)]);
        const local = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner);
        const peer = (host: Host) => [host.controlPath(path, root), host.name] as const;
        const configs = yield* Cache.makeWith(
            Effect.fnUntraced(function* (host: Host) {
                const files = yield* Effect.fromResult(host.configFiles(path, root));
                yield* Effect.forEach(Array.dedupe(Record.keys(files).map(path.dirname)), (directory) => fs.makeDirectory(directory, { recursive: true, mode: 0o700 }), { discard: true });
                yield* Effect.forEach(
                    Record.toEntries(files),
                    Effect.fnUntraced(function* ([file, text]) {
                        const tempFile = path.join(yield* fs.makeTempDirectoryScoped({ directory: path.dirname(file) }), path.basename(file));
                        yield* fs.writeFileString(tempFile, text, { mode: 0o600 });
                        yield* fs.rename(tempFile, file);
                    }, Effect.scoped),
                    { concurrency: 'unbounded', discard: true },
                );
            }),
            { capacity: Number.POSITIVE_INFINITY, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
        );
        const masters = yield* Cache.makeWith(
            Effect.fnUntraced(function* (host: Host) {
                yield* Cache.get(configs, host);
                yield* Option.isSome(yield* Mux.check(...peer(host), hostTimeout(host)))
                    ? Effect.void
                    : Effect.firstSuccessOf(host.masterCommands(path, root).map((words) => local(run(words, { within: hostTimeout(host), env: posixEnv })))).pipe(
                          Effect.catchTags({
                              ExitError: (exit) => SshError.of({ _tag: 'Unreachable', ...Option.getOrUndefined(Option.map(Option.liftPredicate(exit.stderr.trim(), String.isNonEmpty), (output) => ({ output }))) }, host.name)(exit),
                              TimeoutError: SshError.of({ _tag: 'Unreachable' }, host.name),
                          }),
                      );
            }),
            { capacity: Number.POSITIVE_INFINITY, timeToLive: () => Duration.zero },
        );
        const dial = Effect.fn('Ssh.dial')(function* (host: Host, target: Address.HostPort | NetAddress.UnixPathAddress) {
            yield* ensure(masters, host);
            return yield* Mux.dial(...peer(host), target, hostTimeout(host));
        });
        return {
            configure: Effect.fn('Ssh.configure')(function* (host: Host) {
                return yield* ensure(configs, host);
            }),
            dial,
            run: Effect.fn('Ssh.run')(function* <E = never, R = never>(host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: { readonly env?: ChildProcess.CommandOptions['env']; readonly stdin?: Stream.Stream<Uint8Array, E, R> | undefined }) {
                yield* ensure(masters, host);
                const { stdout, stderr, exit } = yield* Mux.exec(...peer(host), words, { ...options, format: host.shell, timeout: hostTimeout(host) });
                const [out, err, code] = yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), stderr.pipe(Stream.decodeText, Stream.mkString), exit], { concurrency: 'unbounded' });
                return code === 0 ? out : yield* ExitError.of({ command: CommandLine.display(words, { format: host.shell }), code, stdout: out, stderr: err });
            }, Effect.scoped),
            spawn: Effect.fn('Ssh.spawn')(function* (host: Host, words: Array.NonEmptyReadonlyArray<string>, options?: ChildProcess.CommandOptions) {
                const env = { ...options?.env, ...posixEnv };
                const sendEnv = Record.keys(Record.filter(env, Predicate.isNotUndefined));
                const argv = yield* Effect.fromResult(host.command(path, root, words, sendEnv));
                yield* Array.isReadonlyArrayNonEmpty(sendEnv) ? ensure(configs, host) : ensure(masters, host);
                return yield* local(spawn(argv, { ...options, env }));
            }),
            copy: Effect.fn('Ssh.copy')(function* (host: Host, direction: Parameters<Host['copyCommand']>[2], source: string, target: string, timeout?: Duration.Input) {
                yield* ensure(masters, host);
                yield* local(run(host.copyCommand(path, root, direction, source, target), { within: timeout, env: posixEnv }));
            }),
            forward: Effect.fn('Ssh.forward')(function* (host: Host, spec: Forward) {
                yield* ensure(masters, host);
                if (spec._tag !== 'Local') {
                    yield* Mux.proxy(...peer(host), hostTimeout(host));
                    return yield* Effect.acquireRelease(Mux.forward(...peer(host), spec, hostTimeout(host)), () => Effect.ignore(Mux.cancel(...peer(host), spec, hostTimeout(host))));
                }
                const [listenOptions, label] = Match.valueTags(spec.bind, { HostPort: (at) => [{ host: Address.formatHost(at.host), port: at.port }, Address.formatHostPort(at)] as const, UnixPathAddress: (at) => [{ path: at.path }, NetAddress.formatUnixPath(at)] as const });
                const server = yield* listen({ ...listenOptions, allowHalfOpen: true }).pipe(Effect.mapError(SshError.of({ _tag: 'Refused', detail: `bind ${label}` }, host.name)));
                yield* Effect.forkScoped(server.run((inbound) => bridge(inbound, dial(host, spec.connect))));
                return spec;
            }, acquireScoped),
        };
    }),
}) {
    static readonly layer = (folder: string) => Layer.effect(this, this.make(folder));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const acquireScoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>) {
    const scope = yield* Scope.fork(yield* Effect.scope);
    return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
});
const hostTimeout = (host: Host) => Option.getOrUndefined(host.timeout);
const ensure = <E>(cache: Cache.Cache<Host, void, E>, host: Host) => Effect.andThen(Effect.annotateCurrentSpan('server.address', host.name), Cache.get(cache, host));
const bridge = Effect.fnUntraced(
    function* <E, R>(inbound: Socket.Socket, connect: Effect.Effect<Socket.Socket, E, R>) {
        const up = yield* Socket.readerBytes(inbound);
        const outbound = yield* connect;
        const down = yield* Socket.readerBytes(outbound);
        yield* Effect.forEach(
            [
                [up, outbound],
                [down, inbound],
            ] as const,
            ([pull, target]) =>
                target.writer.pipe(
                    Effect.flatMap((writer) => Effect.forever(Effect.flatMap(pull, writer.writeAll))),
                    Effect.scoped,
                    Effect.catchReason('SocketError', 'SocketCloseError', () => Effect.void),
                ),
            { concurrency: 'unbounded', discard: true },
        );
    },
    Effect.scoped,
    Effect.ignore({ log: 'Warn' }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ssh };
