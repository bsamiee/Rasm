import { connect, type NetConnectOpts } from 'node:net';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { ExitError } from '@rasm/process/errors';
import { Ssh } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { SshError } from '@rasm/ssh/errors';
import { containers } from '@rasm/testing/containers';
import { Array, Cause, Context, Deferred, Effect, Fiber, FileSystem, Formatter, Layer, Match, Option, Path, pipe, Queue, Record, Schema, Stream, String } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { GenericContainer, Wait } from 'testcontainers';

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

// --- [SERVICES] ------------------------------------------------------------------------

class Sshd extends Context.Service<Sshd>()('@rasm/test-ssh/sshd', {
    make: Effect.gen(function* () {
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
            try: () => GenericContainer.fromDockerfile(fileURLToPath(containers.ssh.context)).withBuildkit().build(containers.ssh.image, { deleteOnExit: false }),
            catch: (cause) => new Cause.UnknownError(cause, `${containers.ssh.image} image failed to build`),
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
        const execContainer = (...words: readonly string[]) =>
            Effect.tryPromise({ try: () => container.exec([...words]), catch: (cause) => new Cause.UnknownError(cause, `the container refused ${words.join(' ')}`) }).pipe(
                Effect.filterOrFail(
                    ({ exitCode }) => exitCode === 0,
                    ({ exitCode, output }) => new Cause.UnknownError(output, `${words.join(' ')} exited ${exitCode} in the container: ${output}`),
                ),
                Effect.map(({ stdout }) => stdout),
            );
        const freePorts = yield* Queue.bounded<number>(spare.length);
        yield* Queue.offerAll(freePorts, spare);
        const mappedPort = (inside: number) => ({ inside, dial: { host: container.getHost(), port: container.getMappedPort(inside) } });
        const port = Effect.acquireRelease(Queue.take(freePorts), (taken) => Queue.offer(freePorts, taken)).pipe(Effect.map(mappedPort));
        const execIgnore = (...words: readonly string[]) => Effect.promise(() => container.exec([...words]));
        const scratch = Effect.acquireRelease(execContainer('mktemp', '-d').pipe(Effect.map(String.trim)), (made) => execIgnore('rm', '-rf', made));
        const client = Effect.gen(function* () {
            const folder = yield* fs.makeTempDirectoryScoped();
            const ssh = yield* Ssh.make(folder);
            const closeMasters = Effect.flatMap(
                fs.readDirectory(folder),
                Effect.forEach((name) => Effect.ignore(spawner.exitCode(ChildProcess.make('ssh', ['-O', 'exit', '-S', path.join(folder, name, 'control'), '--', name], { stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }))), { concurrency: 'unbounded', discard: true }),
            );
            yield* Effect.addFinalizer(() => Effect.ignore(closeMasters));
            return { ssh, folder };
        });
        return {
            files,
            trusted,
            signer,
            principal,
            name: container.getHostname(),
            served: mappedPort(served),
            port,
            startSshd: (inside: number) => Effect.acquireRelease(execContainer('/usr/sbin/sshd', '-p', `${inside}`, ...policy), () => execIgnore('pkill', '-KILL', '-f', `^sshd: /usr/sbin/sshd -p ${inside} `)),
            scratch,
            hostFor: (name: string, fields: Readonly<Record<string, unknown>> = {}) =>
                Schema.decodeEffect(Destination)({ name, user: 'root', ...mappedPort(served).dial, identity: { _tag: 'Key', file: files.client }, trust: { _tag: 'HostKeys', keys: [trusted] }, route: { _tag: 'Direct', preferred: [] }, persist: 30_000, ...fields }),
            client,
        };
    }),
}) {
    // --- [LAYERS]

    static readonly layer = this.make.pipe(Layer.effect(this), Layer.provideMerge(layer));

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
