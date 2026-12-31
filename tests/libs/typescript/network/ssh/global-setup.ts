import { lookup } from 'node:dns/promises';
import { posix } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import manifest from '@rasm/testing/package.json' with { type: 'json' };
import { provideScoped } from '@rasm/testing/provide-scoped';
import { Container } from '@rasm/testing/server/container';
import { Array, Cause, Effect, FileSystem, Path, Record, String, Struct } from 'effect';
import { NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { GenericContainer, Wait } from 'testcontainers';

// --- [VALUES] --------------------------------------------------------------------------

const SSH_PORT = 22;
const reserved = Array.range(2201, 2216);

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly sshd: Effect.Success<typeof start>;
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

const start = Effect.gen(function* () {
    const [fs, path, spawner] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const keys = yield* fs.makeTempDirectoryScoped();
    const keygen = (...args: readonly string[]) =>
        Effect.filterOrFail(
            spawner.exitCode(ChildProcess.make('ssh-keygen', ['-q', ...args], { stdin: 'ignore' })),
            (code) => code === 0,
            (code) => new Cause.UnknownError(code, `ssh-keygen ${args.join(' ')} exited ${code}`),
        );
    const files = Record.map(Struct.Record(['client', 'server', 'authority', 'certified'], keys), (folder, name) => path.join(folder, name));
    yield* Effect.forEach(Record.values(files), (file) => keygen('-t', 'ed25519', '-N', '', '-C', '', '-f', file), { concurrency: 'unbounded' });
    yield* Effect.all([keygen('-s', files.authority, '-I', 'client', '-n', 'root', `${files.certified}.pub`), keygen('-s', files.authority, '-I', 'server', '-h', '-n', 'certified', `${files.server}.pub`)], { concurrency: 'unbounded' });
    const certificate = path.join(keys, 'certificate.pub');
    yield* fs.rename(`${files.certified}-cert.pub`, certificate);
    const publicKey = (file: string) => Effect.map(fs.readFileString(`${file}.pub`), String.trim);
    const [authorized, hostKey, signer] = yield* Effect.all([publicKey(files.client), publicKey(files.server), publicKey(files.authority)]);
    const keyFiles = Record.map({ HostKey: files.server, HostCertificate: `${files.server}-cert.pub`, TrustedUserCAKeys: `${files.authority}.pub` }, (source) => ({ source, target: posix.join('/keys', path.basename(source)) }));
    const options = { ...Record.map(keyFiles, ({ target }) => target), AuthorizedKeysFile: '/keys/authorized', Subsystem: 'sftp internal-sftp', StrictModes: 'no', AcceptEnv: 'SENT TRACEPARENT', MaxStartups: '100:30:100', PerSourcePenalties: 'no', PidFile: 'none' };
    const policy = ['-f', '/dev/null', ...Record.toEntries(options).flatMap(([option, value]) => ['-o', `${option}=${value}`])];
    const container = yield* Container.start(() =>
        new GenericContainer(manifest.nx.metadata.docker.images.sshd)
            .withExposedPorts(SSH_PORT, ...reserved)
            .withTmpFs({ '/tmp': 'rw' })
            .withCopyFilesToContainer(Record.values({ ...keyFiles, HostKey: { ...keyFiles.HostKey, mode: 0o600 } }))
            .withCopyContentToContainer([{ content: `${authorized}\n`, target: '/keys/authorized' }])
            .withEntrypoint(['/usr/sbin/sshd'])
            .withCommand(['-D', '-e', '-p', `${SSH_PORT}`, ...policy])
            .withWaitStrategy(Wait.forLogMessage(`Server listening on ${NetAddress.formatIp(NetAddress.ipv4Unspecified)} port ${SSH_PORT}.`)),
    );
    const { address } = yield* Effect.promise(() => lookup(container.getHost(), { order: 'ipv4first' }));
    const endpoint = (containerPort: number) => ({ containerPort, dial: { host: address, port: container.getMappedPort(containerPort) } });
    return { files: { ...files, 'certificate.pub': certificate }, hostKey, signer, name: container.getHostname(), policy, sshEndpoint: endpoint(SSH_PORT), ports: reserved.map(endpoint) };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = provideScoped('sshd', start.pipe(Effect.provide(layer)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
