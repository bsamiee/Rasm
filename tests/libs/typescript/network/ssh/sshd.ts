import { lookup } from 'node:dns/promises';
import { BoundSocket } from 'node:net';
import { posix } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { it } from '@effect/vitest';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { containerImages } from '@rasm/testing/container-images';
import { Array, Cause, Context, Effect, FileSystem, Layer, Path, Predicate, Queue, Record, Schema, String, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { GenericContainer, Wait } from 'testcontainers';

// --- [VALUES] --------------------------------------------------------------------------

const served = 22;
const spare = Array.range(2201, 2216);

// --- [TYPES] ---------------------------------------------------------------------------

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
        const privateKeys = Record.map(Struct.Record(['client', 'server', 'authority', 'certified'], keys), (folder, name) => path.join(folder, name));
        const files = { ...privateKeys, certificate: path.join(keys, 'certificate.pub') };
        const principal = path.basename(files.certified);
        yield* Effect.forEach(Record.values(privateKeys), (file) => keygen('-t', 'ed25519', '-N', '', '-C', '', '-f', file), { concurrency: 'unbounded' });
        yield* Effect.all([keygen('-s', files.authority, '-I', 'client', '-n', 'root', `${files.certified}.pub`), keygen('-s', files.authority, '-I', 'server', '-h', '-n', principal, `${files.server}.pub`)], { concurrency: 'unbounded' });
        yield* fs.rename(`${files.certified}-cert.pub`, files.certificate);
        const publicKey = (file: string) => Effect.map(fs.readFileString(`${file}.pub`), String.trim);
        const [trusted, signer, authorized] = yield* Effect.all([publicKey(files.server), publicKey(files.authority), publicKey(files.client)]);
        const hostKeys = Record.map({ HostKey: files.server, HostCertificate: `${files.server}-cert.pub`, TrustedUserCAKeys: `${files.authority}.pub` }, (source) => ({ source, target: posix.join('/keys', path.basename(source)) }));
        const authorizedKeys = { content: `${authorized}\n`, target: '/keys/authorized' };
        const policy = [
            '-f',
            '/dev/null',
            ...Object.entries({ ...Record.map({ ...hostKeys, AuthorizedKeysFile: authorizedKeys }, (entry) => entry.target), Subsystem: 'sftp internal-sftp', StrictModes: 'no', AcceptEnv: '*', MaxStartups: '100:30:100', PerSourcePenalties: 'no', PidFile: 'none' }).flatMap(([option, value]) => [
                '-o',
                `${option}=${value}`,
            ]),
        ];
        const container = yield* Effect.acquireDisposable(
            Effect.tryPromise({
                try: () =>
                    new GenericContainer(containerImages.sshd)
                        .withExposedPorts(served, ...spare)
                        .withTmpFs({ '/tmp': 'rw' })
                        .withCopyFilesToContainer(Record.values({ ...hostKeys, HostKey: { ...hostKeys.HostKey, mode: 0o600 } }))
                        .withCopyContentToContainer([authorizedKeys])
                        .withEntrypoint(['/usr/sbin/sshd'])
                        .withCommand(['-D', '-e', '-p', `${served}`, ...policy])
                        .withWaitStrategy(Wait.forLogMessage(`Server listening on ${NetAddress.formatIp(NetAddress.ipv4Unspecified)} port ${served}.`))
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
        const listener = yield* Effect.tryPromise({ try: () => lookup(container.getHost(), { order: 'ipv4first' }), catch: (cause) => new Cause.UnknownError(cause, 'sshd container host did not resolve') });
        const endpoint = (inside: number) => ({ inside, dial: { host: listener.address, port: container.getMappedPort(inside) } });
        const destination = (name: string, fields: Readonly<Record<string, unknown>> = {}) =>
            Schema.decodeEffect(Destination)({ name, user: 'root', ...endpoint(served).dial, identity: { _tag: 'Key', file: files.client }, trust: { _tag: 'HostKeys', keys: [trusted] }, route: { _tag: 'Direct', preferred: [] }, persist: 30_000, ...fields });
        const [, ...station] = yield* Effect.fromOption(Array.head(container.getNetworkNames())).pipe(
            Effect.flatMap((network) => Effect.fromResult(NetAddress.ipv4FromString(container.getIpAddress(network)))),
            Effect.map(NetAddress.ipv4ToOctets),
        );
        const loopback = yield* Effect.fromResult(NetAddress.ipv4FromOctets([127, ...station]));
        const free = yield* Queue.bounded<number>(spare.length);
        yield* Queue.offerAll(free, spare);
        const leased = Effect.acquireRelease(Queue.take(free), (port) => Queue.offer(free, port));
        return {
            files,
            trusted,
            signer,
            principal,
            name: container.getHostname(),
            served: endpoint(served),
            vacant: leased.pipe(
                Effect.map((port) => Host.hostPortUnsafe(loopback, port)),
                Effect.tap(({ host, port }) => Effect.try({ try: () => new BoundSocket({ host: Host.formatHost(host), port }).close(), catch: (cause) => new Cause.UnknownError(cause, `${Host.formatHost(host)} port ${port} cannot be bound`) })),
                Effect.retry({ while: ({ cause }) => Predicate.hasProperty(cause, 'code') && cause.code === 'EADDRINUSE' }),
            ),
            port: Effect.map(leased, endpoint),
            startSshd: (inside: number) => Effect.acquireRelease(exec('/usr/sbin/sshd', '-p', `${inside}`, ...policy), () => Effect.ignore(exec('pkill', '-KILL', '-f', `^sshd: /usr/sbin/sshd -p ${inside} `))),
            scratch: Effect.acquireRelease(exec('mktemp', '-d').pipe(Effect.map(String.trim)), (made) => Effect.ignore(exec('rm', '-rf', made))),
            destination,
            client: Effect.fnUntraced(function* (...address: Parameters<typeof destination>) {
                const host = yield* destination(...address);
                const folder = yield* fs.makeTempDirectoryScoped();
                yield* Effect.addFinalizer(() =>
                    fs
                        .readDirectory(folder)
                        .pipe(
                            Effect.flatMap(Effect.forEach((name) => Effect.ignore(spawner.exitCode(ChildProcess.make('ssh', ['-F', 'none', '-O', 'exit', '-S', path.join(folder, name, 'control'), '--', name], { stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }))), { concurrency: 'unbounded', discard: true })),
                            Effect.ignore,
                        ),
                );
                return { host, ssh: yield* SshClient.make(folder), folder };
            }),
        };
    }),
}) {
    static readonly describe = it.layer(Layer.effect(Sshd, Sshd.make).pipe(Layer.provideMerge(layer)), { excludeTestServices: true, concurrent: true, timeout: '5 minutes' });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sshd };
