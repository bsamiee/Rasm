import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import process from 'node:process';
import { runProcess } from '@rasm/process/run';
import { Array, Cache, Cause, Context, Duration, Effect, Exit, FileSystem, Layer, Match, Option, Path, Predicate, Record, Redacted, Result, Schema } from 'effect';
import { Host } from 'effect/net';
import { ChildProcessSpawner, CommandLine } from 'effect/process';
import { SSHConfig } from 'ssh-config';
import { SshConnection } from '#/connection';
import { Destination } from '#/destination';
import { SshError } from '#/errors';
import type { SshKey } from '#/key';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_CONTROL_PATH = (process.platform === 'linux' ? 108 : 104) - 18;
const SHUTDOWN = Duration.seconds(5);
const PERSIST = '300';

// --- [TYPES] ---------------------------------------------------------------------------

type Endpoint = Extract<Destination['route'], { readonly _tag: 'Jump' }>['hops'][number];
type Directives = Record.ReadonlyRecord<string, string | string[]>;
type Rendered = readonly [directives: Directives, files: Record.ReadonlyRecord<string, string>, repeated?: readonly Directives[]];

class SshClient extends Context.Service<SshClient>()('@rasm/ssh/client/SshClient', {
    make: Effect.fnUntraced(function* (folder?: string) {
        const [spawner, fs, path] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem, Path.Path]);
        const root = yield* folder === undefined ? fs.makeTempDirectoryScoped({ directory: '/tmp', prefix: 'ssh-' }) : Schema.decodeEffect(Destination.ConfigToken)(folder);
        const masters = new Map<string, number>();
        const endMaster = (controlPath: string) =>
            SshConnection.attach(controlPath, { name: path.dirname(controlPath), timeout: SHUTDOWN }).terminate.pipe(
                Effect.catch(() => Effect.forEach(Array.fromNullishOr(masters.get(controlPath)), (pid) => Effect.sync(() => process.kill(pid, 'SIGKILL')))),
                Effect.exit,
            );
        const terminate = fs.glob('*/*/control', { root }).pipe(Effect.flatMap(Effect.forEach((control) => endMaster(path.join(root, control)), { concurrency: 'unbounded', discard: true })), Effect.ignore);
        yield* folder === undefined ? Effect.addFinalizer(() => terminate) : Effect.void;

        const open = Effect.fnUntraced(function* (destination: Destination) {
            const { name, route } = destination;
            const { hops, preferred, directives } = yield* Match.valueTags(route, {
                Direct: (direct) => Effect.succeed({ preferred: direct.preferred, hops: [], directives: {} }),
                Jump: (jump) => Effect.succeed({ hops: jump.hops, preferred: [], directives: { ProxyJump: jump.hops.map((hop) => hop.name).join(',') } }),
                ProxyCommand: ({ command }) => Effect.map(Effect.fromResult(CommandLine.join(command)), (line) => ({ hops: [], preferred: [], directives: { ProxyCommand: line.toLowerCase() === 'none' ? `'${line}'` : line.replaceAll('%', '%%') } })),
            });
            const names = [name, ...hops.map((hop) => hop.name)];
            yield* new Set(names.map((each) => each.toLowerCase())).size === names.length ? Effect.void : new Cause.IllegalArgumentError(`endpoints: duplicate host name in ${names.join(', ')}`);
            const home = path.join(root, name);
            const render = configuration(destination, hops, directives);
            const stateFolder = path.join(home, hash('sha256', Array.flatten(render('', '').files).join('\0')).slice(0, 8));
            const { config, controlPath, files } = render(`${stateFolder}${path.sep}`, `${home}${path.sep}`);
            const bytes = Buffer.byteLength(controlPath);
            yield* bytes <= MAX_CONTROL_PATH ? Effect.void : new Cause.IllegalArgumentError(`control path: ${bytes} bytes exceeds ${MAX_CONTROL_PATH}-byte limit`);
            yield* (hops.length === 0 && destination.config.length === 0) || Result.getOrUndefined(CommandLine.quote(config)) === config ? Effect.void : new Cause.IllegalArgumentError(`config path: ${config} requires quoting for ProxyJump`);
            yield* fs.makeDirectory(stateFolder, { recursive: true, mode: 0o700 });
            yield* Effect.forEach(
                files,
                Effect.fnUntraced(function* ([file, text]) {
                    const temporary = path.join(yield* fs.makeTempDirectoryScoped({ directory: stateFolder }), path.basename(file));
                    yield* fs.writeFileString(temporary, text, { mode: 0o600 });
                    yield* fs.rename(temporary, file);
                }, Effect.scoped),
                { discard: true },
            );

            const candidates = Array.append(
                preferred.map(({ host, port, timeout }) => ({ timeout, args: ['-o', `HostName=${Host.formatHost(host)}`, ...Option.match(port, { onNone: () => [], onSome: (value) => ['-o', `Port=${value}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(timeout)}`] })),
                { timeout: Option.getOrUndefined(destination.timeout), args: Array.empty<string>() },
            );
            const dial = (...options: readonly string[]) => Effect.firstSuccessOf(candidates.map(({ timeout, args }) => runProcess(['ssh', '-F', config, ...args, ...options, '--', name, 'exit'], { timeout, env: { SHELL: undefined }, detached: false })));
            const checkMaster = SshConnection.attach(controlPath, { name, timeout: SHUTDOWN }).check.pipe(Effect.tap(Option.match({ onNone: () => Effect.void, onSome: (pid) => Effect.sync(() => masters.set(controlPath, pid)) })));
            const establish = Effect.andThen(dial(), checkMaster).pipe(
                Effect.flatMap(Option.match({ onNone: () => Effect.andThen(dial('-o', `ControlPersist=${PERSIST}`), checkMaster), onSome: Effect.succeedSome })),
                Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
                Effect.catchTags({ ProcessError: (processError) => SshError.of({ _tag: 'Unreachable', output: processError.stderr.trim() }, name, processError), PlatformError: SshError.from({ _tag: 'Unreachable' }, name) }),
                Effect.asVoid,
            );
            return new SshConnection({ name, controlPath, args: ['-F', config], shell: destination.shell, refusedEnv: destination.refusedEnv, timeout: Option.getOrElse(destination.timeout, () => Duration.infinity), establish });
        });
        const connections = yield* Cache.makeWith(open, { capacity: Infinity, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
        return {
            connect: Effect.fn('SshClient.connect')(function* (...[target, overrides]: readonly [target: string, overrides?: Partial<typeof Destination.Encoded>] | readonly [target: typeof Destination.Encoded | Destination]) {
                const destination = yield* isDestination(target) ? Effect.succeed(target) : decodeDestination(Predicate.isString(target) ? { ...parseTarget(target), ...overrides } : target);
                return yield* Cache.get(connections, destination);
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make());
    static readonly layerShared = (folder: string) => Layer.effect(this, this.make(folder));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDestination = Schema.is(Destination);
const decodeDestination = Schema.decodeEffect(Destination);
const parseTarget = (target: string): typeof Destination.Encoded => {
    const { user, host = '', port } = { ...(/^ssh:\/\/(?:(?<user>[^@]*)@)?\[?(?<host>[^\/\[\]]+?)\]?(?::(?<port>\d+))?\/?$/v.exec(target) ?? /^(?:(?<user>.*)@)?(?<host>[^@]*)$/v.exec(target))?.groups };
    return { name: host.replaceAll(':', '_'), ...(host.includes(':') && { host }), ...(user !== undefined && { user }), ...(port !== undefined && { port: Number(port) }), config: ['~/.ssh/config', '/etc/ssh/ssh_config'] };
};

const configuration = (destination: Destination, hops: readonly Endpoint[], route: Directives) => (state: string, home: string) => {
    const { persist, keepalive, timeout, compression, config: configFiles } = destination;
    const controlPath = `${state}control`;
    const strict = { GlobalKnownHostsFile: 'none', StrictHostKeyChecking: 'yes', UpdateHostKeys: 'no' };
    const empty = (): Rendered => [{}, {}];
    const endpoints = Array.map(Array.make<[Endpoint, ...Endpoint[]]>(destination, ...hops), ({ name, host, port, user, identity, trust }) => {
        const file = `${state}${name}`;
        const known = `${file}.known`;
        const pinHostKeys = (marker: string, keys: readonly SshKey[]): Rendered => [{ ...strict, HostKeyAlias: name, UserKnownHostsFile: [known] }, { [known]: keys.map((key) => `${marker}${name} ${key.toString()}\n`).join('') }];
        const [credentials, identities, repeated = []] = Option.match(identity, {
            onNone: empty,
            onSome: (identityCase) =>
                Match.value(identityCase).pipe(
                    Match.withReturnType<Rendered>(),
                    Match.tagsExhaustive({
                        File: ({ paths: [first, ...others], certificate }) => [{ IdentityFile: first, ...Record.getSomes({ CertificateFile: certificate }), IdentitiesOnly: 'yes', IdentityAgent: 'none' }, {}, others.map((path) => ({ IdentityFile: path }))],
                        PrivateKey: ({ key, certificate }) => [
                            { IdentityFile: `${file}.key`, ...Record.getSomes({ CertificateFile: Option.as(certificate, `${file}-cert.pub`) }), IdentitiesOnly: 'yes', IdentityAgent: 'none' },
                            { [`${file}.key`]: `${Redacted.value(key).trimEnd()}\n`, ...Record.getSomes({ [`${file}-cert.pub`]: Option.map(certificate, (sshCertificate) => `${sshCertificate.toString()}\n`) }) },
                        ],
                        Agent: ({ socket, key, forwarded }) => [
                            { IdentityFile: Option.isSome(key) ? `${file}.pub` : 'none', ...Record.getSomes({ IdentityAgent: socket, IdentitiesOnly: Option.as(key, 'yes') }), ...(forwarded && { ForwardAgent: [Option.getOrElse(socket, () => 'yes')] }) },
                            Record.getSomes({ [`${file}.pub`]: Option.map(key, (publicKey) => `${publicKey.toString()}\n`) }),
                        ],
                        None: () => [{ IdentityFile: 'none', IdentityAgent: 'none' }, {}],
                    }),
                ),
        });
        const [policy, hosts] = Option.match(trust, {
            onNone: empty,
            onSome: (trustCase) =>
                Match.value(trustCase).pipe(
                    Match.withReturnType<Rendered>(),
                    Match.tagsExhaustive({
                        HostKeys: ({ keys }) => pinHostKeys('', keys),
                        CertAuthority: ({ keys }) => pinHostKeys('@cert-authority ', keys),
                        KnownHosts: ({ files }) => [{ ...strict, UserKnownHostsFile: [...files] }, {}],
                        AcceptNew: ({ knownHosts }) => [{ ...strict, StrictHostKeyChecking: 'accept-new', ...Option.match(knownHosts, { onNone: () => ({ HostKeyAlias: name, UserKnownHostsFile: [`${home}tofu_hosts`] }), onSome: (knownHostsFile) => ({ UserKnownHostsFile: [knownHostsFile] }) }) }, {}],
                    }),
                ),
        });
        const endpoint = { Host: name, ...Record.getSomes({ HostName: Option.map(host, Host.formatHost), User: user, Port: Option.map(port, String) }), ...credentials, ...policy };
        return { files: Record.toEntries({ ...identities, ...hosts }), blocks: Array.make<[Directives, ...Directives[]]>(endpoint, ...repeated) };
    });
    const [[main, ...repeated], ...hopBlocks] = Array.map(endpoints, ({ blocks }) => blocks);
    const text = [
        { ...main, ...route, ControlMaster: 'auto', ControlPath: [controlPath], ...Record.getSomes({ ControlPersist: Option.map(persist, (duration) => `${Duration.toSeconds(duration)}`) }) },
        ...repeated,
        ...hopBlocks.flat(),
        {
            Host: '*',
            BatchMode: 'yes',
            ExitOnForwardFailure: 'yes',
            RemoteCommand: 'none',
            SessionType: 'default',
            StreamLocalBindUnlink: 'yes',
            ...(compression && { Compression: 'yes' }),
            ...Record.getSomes({ ConnectTimeout: Option.map(timeout, (limit) => `${Duration.toSeconds(limit)}`), ServerAliveInterval: Option.map(keepalive, ({ interval }) => `${Duration.toSeconds(interval)}`), ServerAliveCountMax: Option.map(keepalive, ({ count }) => `${count}`) }),
            ...(configFiles.length > 0 && { Include: [...configFiles] }),
            ControlPersist: PERSIST,
        },
    ]
        .reduce((document, block) => document.append(block), new SSHConfig())
        .toString();
    const config = `${state}config`;
    return { config, controlPath, files: [...endpoints.flatMap(({ files }) => files), [config, text] as const] };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshClient };
