import { lookup } from 'node:dns/promises';
import { posix } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import manifest from '@rasm/testing/package.json' with { type: 'json' };
import { provideScoped } from '@rasm/testing/provide-scoped';
import { Array, Cause, Effect, FileSystem, Path, Record, String, Struct } from 'effect';
import { NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { GenericContainer, Wait } from 'testcontainers';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly sshd: { readonly keys: string; readonly host: string; readonly name: string; readonly policy: readonly string[]; readonly ports: Readonly<Record<string, number>> };
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

const SSH_PORT = 22;
const listening = [SSH_PORT, ...Array.range(2201, 2216)];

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
    yield* fs.rename(`${files.certified}-cert.pub`, path.join(keys, 'certificate.pub'));
    const authorized = yield* Effect.map(fs.readFileString(`${files.client}.pub`), String.trim);
    const keyFiles = Record.map({ HostKey: files.server, HostCertificate: `${files.server}-cert.pub`, TrustedUserCAKeys: `${files.authority}.pub` }, (source) => ({ source, target: posix.join('/keys', path.basename(source)) }));
    const options = { ...Record.map(keyFiles, ({ target }) => target), AuthorizedKeysFile: '/keys/authorized', Subsystem: 'sftp internal-sftp', StrictModes: 'no', AcceptEnv: 'SENT TRACEPARENT', MaxStartups: '100:30:100', PerSourcePenalties: 'no', PidFile: 'none' };
    const policy = ['-f', '/dev/null', ...Record.toEntries(options).flatMap(([option, value]) => ['-o', `${option}=${value}`])];
    const container = yield* Effect.acquireDisposable(
        Effect.promise(() =>
            new GenericContainer(manifest.nx.metadata.docker.images.sshd)
                .withExposedPorts(...listening)
                .withTmpFs({ '/tmp': 'rw' })
                .withCopyFilesToContainer(Record.values({ ...keyFiles, HostKey: { ...keyFiles.HostKey, mode: 0o600 } }))
                .withCopyContentToContainer([{ content: `${authorized}\n`, target: '/keys/authorized' }])
                .withEntrypoint(['/usr/sbin/sshd'])
                .withCommand(['-D', '-e', '-p', `${SSH_PORT}`, ...policy])
                .withWaitStrategy(Wait.forLogMessage(`Server listening on ${NetAddress.formatIp(NetAddress.ipv4Unspecified)} port ${SSH_PORT}.`))
                .start(),
        ),
    );
    const { address } = yield* Effect.promise(() => lookup(container.getHost(), { order: 'ipv4first' }));
    return { keys, host: address, name: container.getHostname(), policy, ports: Object.fromEntries(listening.map((port) => [port, container.getMappedPort(port)])) };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = provideScoped('sshd', start.pipe(Effect.provide(layer)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
