import { connect, type NetConnectOpts } from 'node:net';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { ExitError } from '@rasm/process/errors';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { SshError } from '@rasm/ssh/errors';
import { Array, Cause, Context, Deferred, Effect, Fiber, FileSystem, Formatter, Layer, Match, Option, Path, type PlatformError, pipe, Queue, Record, Schema, type Scope, Stream, String } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { GenericContainer, Wait } from 'testcontainers';
import { inject } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

interface SshdEndpoint {
    readonly inside: number;
    readonly dial: { readonly host: string; readonly port: number };
}

interface SshdFiles {
    readonly client: string;
    readonly server: string;
    readonly authority: string;
    readonly certified: string;
    readonly certificate: string;
}

interface SshdRuntime {
    readonly files: SshdFiles;
    readonly trusted: string;
    readonly signer: string;
    readonly name: string;
    readonly served: SshdEndpoint;
    readonly execContainer: (...words: readonly string[]) => Effect.Effect<string, Cause.UnknownError>;
    readonly execIgnore: (...words: readonly string[]) => Effect.Effect<void>;
    readonly port: Effect.Effect<SshdEndpoint, Cause.UnknownError, Scope.Scope>;
}

declare module 'vitest' {
    interface ProvidedContext {
        readonly sshd?:
            | {
                  readonly controlUrl: string;
                  readonly files: SshdFiles;
                  readonly trusted: string;
                  readonly signer: string;
                  readonly name: string;
                  readonly served: SshdEndpoint;
              }
            | undefined;
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const served = 22;
const spare = Array.range(2201, 2216);
const principal = 'certified';
const policy = [
    '-f',
    '/dev/null',
    ...Record.collect(
        { HostKey: '/keys/server', HostCertificate: '/keys/server-cert.pub', TrustedUserCAKeys: '/keys/authority.pub', AuthorizedKeysFile: '/keys/authorized', Subsystem: 'sftp internal-sftp', StrictModes: 'no', AcceptEnv: '*', MaxStartups: '100', PerSourcePenalties: 'no', PidFile: 'none' },
        (option, value) => ['-o', `${option}=${value}`],
    ).flat(),
];

// --- [MODELS] --------------------------------------------------------------------------

const ExecBody = Schema.Struct({ words: Schema.Array(Schema.String) });
const EmptyBody = Schema.Struct({});
const ReleaseBody = Schema.Struct({ inside: Schema.Int });
const ExecResponse = Schema.Struct({ exitCode: Schema.Int, stdout: Schema.String, output: Schema.String });
const EndpointResponse = Schema.Struct({ inside: Schema.Int, dial: Schema.Struct({ host: Schema.String, port: Schema.Int }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const postJson = <A, B>({ http, url, reqSchema, body, resSchema }: { readonly http: HttpClient.HttpClient; readonly url: string; readonly reqSchema: Schema.Codec<A, Schema.Json, never, never>; readonly body: A; readonly resSchema: Schema.Codec<B, Schema.Json, never, never> }): Effect.Effect<B, Cause.UnknownError> =>
    Schema.encodeEffect(Schema.fromJsonString(reqSchema))(body).pipe(
        Effect.flatMap((json) => http.execute(HttpClientRequest.post(url).pipe(HttpClientRequest.bodyText(json, 'application/json')))),
        Effect.flatMap(HttpClientResponse.schemaBodyJson(resSchema)),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `sshd control request failed: ${url}`)),
    );

const boot = Effect.gen(function* () {
    const [fs, path, spawner] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const keys = yield* fs.makeTempDirectoryScoped();
    const keygen = (...args: readonly string[]) =>
        Effect.filterOrFail(
            spawner.exitCode(ChildProcess.make('ssh-keygen', ['-q', ...args], { stdin: 'ignore' })),
            (code) => code === 0,
            (code) => new Cause.UnknownError(code, `ssh-keygen ${args.join(' ')} exited ${code}`),
        );
    const files = Record.map({ client: 'client', server: 'server', authority: 'authority', certified: 'certified', certificate: 'certificate.pub' }, (name) => path.join(keys, name));
    yield* Effect.forEach([files.client, files.server, files.authority, files.certified], (file) => keygen('-t', 'ed25519', '-N', '', '-C', '', '-f', file), { concurrency: 'unbounded' });
    yield* Effect.all([keygen('-s', files.authority, '-I', 'client', '-n', 'root', `${files.certified}.pub`), keygen('-s', files.authority, '-I', 'server', '-h', '-n', principal, `${files.server}.pub`)], { concurrency: 'unbounded' });
    yield* fs.rename(`${files.certified}-cert.pub`, files.certificate);
    const readPublicKey = (file: string) => Effect.map(fs.readFileString(`${file}.pub`), String.trim);
    const [trusted, signer, authorized] = yield* Effect.all([readPublicKey(files.server), readPublicKey(files.authority), readPublicKey(files.client)]);
    const image = yield* Effect.tryPromise({
        try: () =>
            GenericContainer.fromDockerfile(fileURLToPath(new URL('./', import.meta.url)))
                .withBuildkit()
                .build('rasm/test-ssh', { deleteOnExit: false }),
        catch: (cause) => new Cause.UnknownError(cause, 'rasm/test-ssh image failed to build'),
    });
    const defined = image
        .withExposedPorts(served, ...spare)
        .withTmpFs({ '/tmp': 'rw' })
        .withCopyFilesToContainer([
            { source: files.server, target: '/keys/server', mode: 0o600 },
            { source: `${files.server}-cert.pub`, target: '/keys/server-cert.pub' },
            { source: `${files.authority}.pub`, target: '/keys/authority.pub' },
        ])
        .withCopyContentToContainer([{ content: `${authorized}\n`, target: '/keys/authorized' }])
        .withCommand(['/usr/sbin/sshd', '-D', '-e', '-p', `${served}`, ...policy])
        .withWaitStrategy(Wait.forLogMessage(`Server listening on 0.0.0.0 port ${served}.`));
    const container = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => defined.start(), catch: (cause) => new Cause.UnknownError(cause, 'sshd container failed to start') }));
    return {
        container,
        files,
        trusted,
        signer,
        spare,
        mappedPort: (inside: number): SshdEndpoint => ({ inside, dial: { host: container.getHost(), port: container.getMappedPort(inside) } }),
    };
});

// --- [SERVICES] ------------------------------------------------------------------------

class Sshd extends Context.Service<Sshd>()('@rasm/test-ssh/sshd', {
    make: Effect.gen(function* () {
        const [fs, path, spawner, http] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, HttpClient.HttpClient]);
        const shared: SshdRuntime = yield* Option.fromUndefinedOr(inject('sshd')).pipe(
            Option.match({
                onSome: (held): Effect.Effect<SshdRuntime, Cause.UnknownError | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path | ChildProcessSpawner.ChildProcessSpawner | Scope.Scope> =>
                    Effect.succeed({
                        files: held.files,
                        trusted: held.trusted,
                        signer: held.signer,
                        name: held.name,
                        served: held.served,
                        execContainer: (...words) =>
                            postJson({ http, url: `${held.controlUrl}/exec`, reqSchema: ExecBody, body: { words }, resSchema: ExecResponse }).pipe(
                                Effect.filterOrFail(
                                    ({ exitCode }) => exitCode === 0,
                                    ({ exitCode, output }) => new Cause.UnknownError(output, `${words.join(' ')} exited ${exitCode} in the container: ${output}`),
                                ),
                                Effect.map(({ stdout }) => stdout),
                            ),
                        execIgnore: (...words) => Effect.ignore(postJson({ http, url: `${held.controlUrl}/exec`, reqSchema: ExecBody, body: { words }, resSchema: ExecResponse })),
                        port: Effect.acquireRelease(postJson({ http, url: `${held.controlUrl}/port/acquire`, reqSchema: EmptyBody, body: {}, resSchema: EndpointResponse }), ({ inside }) =>
                            Effect.ignore(postJson({ http, url: `${held.controlUrl}/port/release`, reqSchema: ReleaseBody, body: { inside }, resSchema: Schema.Json })),
                        ),
                    }),
                onNone: Effect.fnUntraced(function* () {
                    const booted = yield* boot;
                    const freePorts = yield* Queue.bounded<number>(spare.length);
                    yield* Queue.offerAll(freePorts, spare);
                    return {
                        files: booted.files,
                        trusted: booted.trusted,
                        signer: booted.signer,
                        name: booted.container.getHostname(),
                        served: booted.mappedPort(served),
                        execContainer: (...words) =>
                            Effect.tryPromise({ try: () => booted.container.exec([...words]), catch: (cause) => new Cause.UnknownError(cause, `the container refused ${words.join(' ')}`) }).pipe(
                                Effect.filterOrFail(
                                    ({ exitCode }) => exitCode === 0,
                                    ({ exitCode, output }) => new Cause.UnknownError(output, `${words.join(' ')} exited ${exitCode} in the container: ${output}`),
                                ),
                                Effect.map(({ stdout }) => stdout),
                            ),
                        execIgnore: (...words) => Effect.ignore(Effect.promise(() => booted.container.exec([...words]))),
                        port: Effect.acquireRelease(Queue.take(freePorts), (taken) => Queue.offer(freePorts, taken)).pipe(Effect.map(booted.mappedPort)),
                    } satisfies SshdRuntime;
                }),
            }),
        );
        const scratch = Effect.acquireRelease(shared.execContainer('mktemp', '-d').pipe(Effect.map(String.trim)), (made) => shared.execIgnore('rm', '-rf', made));
        const client = Effect.gen(function* () {
            const folder = yield* fs.makeTempDirectoryScoped();
            const ssh = yield* SshClient.make(folder);
            const closeMasters = Effect.flatMap(
                fs.readDirectory(folder),
                Effect.forEach((name) => Effect.ignore(spawner.exitCode(ChildProcess.make('ssh', ['-O', 'exit', '-S', path.join(folder, name, 'control'), '--', name], { stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }))), { concurrency: 'unbounded', discard: true }),
            );
            yield* Effect.addFinalizer(() => Effect.ignore(closeMasters));
            return { ssh, folder };
        });
        return {
            files: shared.files,
            trusted: shared.trusted,
            signer: shared.signer,
            principal,
            name: shared.name,
            served: shared.served,
            port: shared.port,
            startSshd: (inside: number) => Effect.acquireRelease(shared.execContainer('/usr/sbin/sshd', '-p', `${inside}`, ...policy), () => shared.execIgnore('pkill', '-KILL', '-f', `^sshd: /usr/sbin/sshd -p ${inside} `)),
            scratch,
            hostFor: (name: string, fields: Readonly<Record<string, unknown>> = {}) =>
                Schema.decodeEffect(Destination)({ name, user: 'root', ...shared.served.dial, identity: { _tag: 'Key', file: shared.files.client }, trust: { _tag: 'HostKeys', keys: [shared.trusted] }, route: { _tag: 'Direct', preferred: [] }, persist: 30_000, ...fields }),
            client,
        };
    }),
}) {
    // --- [LAYERS]

    static readonly boot = boot;

    static readonly layer = this.make.pipe(Layer.effect(this), Layer.provideMerge(Layer.merge(layer, FetchHttpClient.layer)));

    // --- [OBSERVATIONS]

    static readonly openProbe = Effect.fnUntraced(function* (options: NetConnectOpts, sent: Uint8Array = new Uint8Array()) {
        const first = yield* Deferred.make<Option.Option<string>>();
        const answers = fromReadable({
            evaluate: () => {
                const socket = connect(options);
                socket.write(sent);
                return socket;
            },
        });
        const read = Stream.runForEach(answers, (chunk) => Deferred.succeed(first, Option.some(new TextDecoder('latin1').decode(chunk))));
        const closed = yield* read.pipe(Effect.matchEffect({ onSuccess: () => Deferred.succeed(first, Option.some('')), onFailure: () => Deferred.succeed(first, Option.none()) }), Effect.forkScoped);
        return { first: yield* Deferred.await(first), closed: Fiber.join(closed) };
    });
    static readonly probe = (options: NetConnectOpts, sent?: Uint8Array) => Effect.map(Sshd.openProbe(options, sent), ({ first }) => first).pipe(Effect.scoped);
    static readonly classify = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        Effect.match(effect, {
            onSuccess: () => 'reached',
            onFailure: (error) =>
                Match.value<unknown>(error).pipe(
                    Match.when(Schema.is(ExitError), ({ reason }) => ExitError.fields.reason.match(reason, { Exited: ({ code }) => `Exit ${code}`, Signaled: ({ signal }) => `Signal ${signal}` })),
                    Match.when(Schema.is(SshError), ({ reason }) => reason._tag),
                    Match.orElse(Formatter.format),
                ),
        });
    static readonly readLine = (handle: ChildProcessSpawner.ChildProcessHandle, subject: string) =>
        pipe(
            handle.stdout,
            Stream.decodeText,
            Stream.splitLines,
            Stream.runHead,
            Effect.flatMap(
                Option.match({
                    onSome: Effect.succeed,
                    onNone: () => Effect.flatMap(handle.exitCode, (code) => Effect.fail(new Cause.UnknownError(code, `${subject} exited ${code} before it printed a line`))),
                }),
            ),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sshd };
