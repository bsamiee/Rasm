import { BoundSocket } from 'node:net';
import { layer } from '@effect/platform-node/NodeServices';
import { it } from '@effect/vitest';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { containerImages } from '@rasm/testing/container-images';
import { Array, Cause, Context, Effect, FileSystem, Layer, Path, Queue, Record, Schema, String } from 'effect';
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
        { HostKey: '/keys/server', HostCertificate: '/keys/server-cert.pub', TrustedUserCAKeys: '/keys/authority.pub', AuthorizedKeysFile: '/keys/authorized', Subsystem: 'sftp internal-sftp', StrictModes: 'no', AcceptEnv: '*', MaxStartups: '100:30:100', PerSourcePenalties: 'no', PidFile: 'none' },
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
        const publicKey = (file: string) => Effect.map(fs.readFileString(`${file}.pub`), String.trim);
        const [trusted, signer, authorized] = yield* Effect.all([publicKey(files.server), publicKey(files.authority), publicKey(files.client)]);
        const container = yield* Effect.acquireDisposable(
            Effect.tryPromise({
                try: () =>
                    new GenericContainer(containerImages.sshd)
                        .withExposedPorts(served, ...spare)
                        .withTmpFs({ '/tmp': 'rw' })
                        .withCopyFilesToContainer([
                            { source: files.server, target: '/keys/server', mode: 0o600 },
                            { source: `${files.server}-cert.pub`, target: '/keys/server-cert.pub' },
                            { source: `${files.authority}.pub`, target: '/keys/authority.pub' },
                        ])
                        .withCopyContentToContainer([{ content: `${authorized}\n`, target: '/keys/authorized' }])
                        .withEntrypoint(['/usr/sbin/sshd'])
                        .withCommand(['-D', '-e', '-p', `${served}`, ...policy])
                        .withWaitStrategy(Wait.forLogMessage(`Server listening on 0.0.0.0 port ${served}.`))
                        .start(),
                catch: (cause) => new Cause.UnknownError(cause, 'sshd container failed to start'),
            }),
        );
        const exec = (...words: readonly string[]) =>
            Effect.tryPromise({ try: () => container.exec([...words]), catch: (cause) => new Cause.UnknownError(cause, `${words.join(' ')} failed to start in the container`) }).pipe(
                Effect.filterOrFail(
                    ({ exitCode }) => exitCode === 0,
                    ({ exitCode, output }) => new Cause.UnknownError(output, `${words.join(' ')} exited ${exitCode} in the container: ${output}`),
                ),
                Effect.map(({ stdout }) => stdout),
            );
        const endpoint = (inside: number) => ({ inside, dial: { host: container.getHost(), port: container.getMappedPort(inside) } });
        const free = yield* Queue.bounded<number>(spare.length);
        yield* Queue.offerAll(free, spare);
        return {
            files,
            trusted,
            signer,
            principal,
            name: container.getHostname(),
            served: endpoint(served),
            unbound: Effect.acquireDisposable(Effect.sync(() => new BoundSocket({ host: '127.0.0.1' }))).pipe(
                Effect.map((socket) => socket.address().port),
                Effect.scoped,
            ),
            port: Effect.acquireRelease(Queue.take(free), (inside) => Queue.offer(free, inside)).pipe(Effect.map(endpoint)),
            startSshd: (inside: number) => Effect.acquireRelease(exec('/usr/sbin/sshd', '-p', `${inside}`, ...policy), () => Effect.ignore(exec('pkill', '-KILL', '-f', `^sshd: /usr/sbin/sshd -p ${inside} `))),
            scratch: Effect.acquireRelease(exec('mktemp', '-d').pipe(Effect.map(String.trim)), (made) => Effect.ignore(exec('rm', '-rf', made))),
            destination: (name: string, fields: Readonly<Record<string, unknown>> = {}) =>
                Schema.decodeEffect(Destination)({ name, user: 'root', ...endpoint(served).dial, identity: { _tag: 'Key', file: files.client }, trust: { _tag: 'HostKeys', keys: [trusted] }, route: { _tag: 'Direct', preferred: [] }, persist: 30_000, ...fields }),
            client: Effect.gen(function* () {
                const folder = yield* fs.makeTempDirectoryScoped();
                yield* Effect.addFinalizer(() =>
                    fs
                        .readDirectory(folder)
                        .pipe(Effect.flatMap(Effect.forEach((name) => Effect.ignore(spawner.exitCode(ChildProcess.make('ssh', ['-F', 'none', '-O', 'exit', '-S', path.join(folder, name, 'control'), '--', name], { stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }))), { concurrency: 'unbounded', discard: true })), Effect.ignore),
                );
                return { ssh: yield* SshClient.make(folder), folder };
            }),
        };
    }),
}) {
    static readonly describe = it.layer(Layer.effect(Sshd, Sshd.make).pipe(Layer.provideMerge(layer)), { excludeTestServices: true, concurrent: true, timeout: '5 minutes' });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sshd };
