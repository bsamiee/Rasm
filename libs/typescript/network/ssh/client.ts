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

type Endpoint = Pick<Destination, 'name' | 'host' | 'port' | 'user' | 'identity' | 'trust'>;
type Directives = Record.ReadonlyRecord<string, string | string[]>;
type Rendered = readonly [directives: Directives, files: Record.ReadonlyRecord<string, string>, repeated?: readonly Directives[]];

class SshClient extends Context.Service<SshClient>()('@rasm/ssh/client/SshClient', {
    make: Effect.fnUntraced(function* (folder?: string) {
        const [spawner, fs, path] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem, Path.Path]);
        const root = yield* folder === undefined ? fs.makeTempDirectoryScoped({ directory: '/tmp', prefix: 'ssh-' }) : Schema.decodeEffect(Destination.ConfigToken)(folder);
        const terminate = fs.glob('*/*/control', { root }).pipe(Effect.flatMap(Effect.forEach((control) => Effect.ignore(SshConnection.attach(path.join(root, control), { name: path.dirname(control), timeout: SHUTDOWN }).terminate), { concurrency: 'unbounded', discard: true })), Effect.ignore);
        yield* folder === undefined ? Effect.addFinalizer(() => terminate) : Effect.void;

        const open = Effect.fnUntraced(function* (destination: Destination) {
            const { name, route } = destination;
            const home = path.join(root, name);
            const state = path.join(home, hash('sha256', Array.flatten(render(destination, '', '').files).join('\0')).slice(0, 8));
            const { config, control, files } = render(destination, `${state}${path.sep}`, `${home}${path.sep}`);
            const names = [name, ...(route._tag === 'Jump' ? route.hops.map((hop) => hop.name) : [])];
            yield* Effect.fromResult(
                Result.all([
                    ...(route._tag === 'ProxyCommand' ? [CommandLine.join(route.command)] : []),
                    Result.liftPredicate(
                        names,
                        (all) => new Set(all.map((each) => each.toLowerCase())).size === all.length,
                        () => new Cause.IllegalArgumentError(`endpoints: duplicate host name in ${names.join(', ')}`),
                    ),
                    Result.liftPredicate(
                        new TextEncoder().encode(control).length,
                        (bytes) => bytes <= MAX_CONTROL_PATH,
                        (bytes) => new Cause.IllegalArgumentError(`control path: ${bytes} bytes exceeds ${MAX_CONTROL_PATH}-byte limit`),
                    ),
                    Result.liftPredicate(
                        config,
                        (file) => (route._tag !== 'Jump' && destination.config.length === 0) || Result.getOrUndefined(CommandLine.quote(file)) === file,
                        (file) => new Cause.IllegalArgumentError(`config path: ${file} requires quoting for ProxyJump`),
                    ),
                ]),
            );
            yield* fs.makeDirectory(state, { recursive: true, mode: 0o700 });
            yield* Effect.forEach(
                files,
                Effect.fnUntraced(function* ([file, text]) {
                    const temporary = path.join(yield* fs.makeTempDirectoryScoped({ directory: state }), path.basename(file));
                    yield* fs.writeFileString(temporary, text, { mode: 0o600 });
                    yield* fs.rename(temporary, file);
                }, Effect.scoped),
                { discard: true },
            );

            const candidates = Array.append(
                (route._tag === 'Direct' ? route.preferred : []).map(({ host, port, timeout }) => ({ timeout, args: ['-o', `HostName=${Host.formatHost(host)}`, ...Option.match(port, { onNone: () => [], onSome: (value) => ['-o', `Port=${value}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(timeout)}`] })),
                { timeout: Option.getOrUndefined(destination.timeout), args: Array.empty<string>() },
            );
            const dial = (...options: readonly string[]) => Effect.firstSuccessOf(candidates.map(({ timeout, args }) => runProcess(['ssh', '-F', config, ...args, ...options, '--', name, 'exit'], { timeout, env: { SHELL: undefined }, detached: false })));
            const establish = Effect.andThen(dial(), SshConnection.attach(control, { name, timeout: SHUTDOWN }).check).pipe(
                Effect.flatMap(Option.match({ onNone: () => dial('-o', `ControlPersist=${PERSIST}`), onSome: () => Effect.void })),
                Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
                Effect.catchTags({ ProcessError: (ended) => SshError.of({ _tag: 'Unreachable', output: ended.stderr.trim() }, name, ended), PlatformError: SshError.from({ _tag: 'Unreachable' }, name) }),
                Effect.asVoid,
            );
            return new SshConnection({ name, control, args: ['-F', config], shell: destination.shell, refusedEnv: destination.refusedEnv, timeout: Option.getOrElse(destination.timeout, () => Duration.infinity), establish });
        });
        const connections = yield* Cache.makeWith(open, { capacity: Infinity, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
        return {
            connect: Effect.fn('SshClient.connect')(function* (...[target, stated]: readonly [target: string, stated?: Partial<typeof Destination.Encoded>] | readonly [target: typeof Destination.Encoded | Destination]) {
                const destination = yield* Schema.is(Destination)(target) ? Effect.succeed(target) : Schema.decodeEffect(Destination)(Predicate.isString(target) ? { ...addressed(target), ...stated } : target);
                return yield* Cache.get(connections, destination);
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make());
    static readonly layerShared = (folder: string) => Layer.effect(this, this.make(folder));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const addressed = (target: string): typeof Destination.Encoded => {
    const { user, host = '', port } = { ...(/^ssh:\/\/(?:(?<user>[^@]*)@)?\[?(?<host>[^\/\[\]]+?)\]?(?::(?<port>\d+))?\/?$/v.exec(target) ?? /^(?:(?<user>.*)@)?(?<host>[^@]*)$/v.exec(target))?.groups };
    return { name: host.replaceAll(':', '_'), ...(host.includes(':') && { host }), ...(user !== undefined && { user }), ...(port !== undefined && { port: Number(port) }), config: ['~/.ssh/config', '/etc/ssh/ssh_config'] };
};

const render = (destination: Destination, state: string, home: string) => {
    const { route, persist, keepalive, timeout, compression, config: included } = destination;
    const control = `${state}control`;
    const strict = { GlobalKnownHostsFile: 'none', StrictHostKeyChecking: 'yes', UpdateHostKeys: 'no' };
    const endpoints = Array.map(Array.make<[Endpoint, ...Endpoint[]]>(destination, ...(route._tag === 'Jump' ? route.hops : [])), ({ name, host, port, user, identity, trust }) => {
        const keyed = Option.map(identity, (stated) => {
            const file = `${state}${name}`;
            return Match.value(stated).pipe(
                Match.withReturnType<Rendered>(),
                Match.tagsExhaustive({
                    File: ({ paths: [first, ...others], certificate }) => [{ IdentityFile: first, ...Record.getSomes({ CertificateFile: certificate }), IdentitiesOnly: 'yes', IdentityAgent: 'none' }, {}, others.map((path) => ({ IdentityFile: path }))],
                    PrivateKey: ({ key, certificate }) => [
                        { IdentityFile: `${file}.key`, ...Record.getSomes({ CertificateFile: Option.as(certificate, `${file}-cert.pub`) }), IdentitiesOnly: 'yes', IdentityAgent: 'none' },
                        { [`${file}.key`]: `${Redacted.value(key).trimEnd()}\n`, ...Record.getSomes({ [`${file}-cert.pub`]: Option.map(certificate, (held) => `${held.toString()}\n`) }) },
                    ],
                    Agent: ({ socket, key, forwarded }) => [
                        { IdentityFile: Option.isSome(key) ? `${file}.pub` : 'none', ...Record.getSomes({ IdentityAgent: socket, IdentitiesOnly: Option.as(key, 'yes') }), ...(forwarded && { ForwardAgent: [Option.getOrElse(socket, () => 'yes')] }) },
                        Record.getSomes({ [`${file}.pub`]: Option.map(key, (held) => `${held.toString()}\n`) }),
                    ],
                    None: () => [{ IdentityFile: 'none', IdentityAgent: 'none' }, {}],
                }),
            );
        });
        const trusted = Option.map(trust, (stated) => {
            const file = `${state}${name}.known`;
            const pinned = (marker: string, keys: readonly SshKey[]): Rendered => [{ ...strict, HostKeyAlias: name, UserKnownHostsFile: [file] }, { [file]: keys.map((key) => `${marker}${name} ${key.toString()}\n`).join('') }];
            return Match.value(stated).pipe(
                Match.withReturnType<Rendered>(),
                Match.tagsExhaustive({
                    HostKeys: ({ keys }) => pinned('', keys),
                    CertAuthority: ({ keys }) => pinned('@cert-authority ', keys),
                    KnownHosts: ({ files }) => [{ ...strict, UserKnownHostsFile: [...files] }, {}],
                    AcceptNew: ({ knownHosts }) => [{ ...strict, StrictHostKeyChecking: 'accept-new', ...Option.match(knownHosts, { onNone: () => ({ HostKeyAlias: name, UserKnownHostsFile: [`${home}tofu_hosts`] }), onSome: (known) => ({ UserKnownHostsFile: [known] }) }) }, {}],
                }),
            );
        });
        const stated = Array.getSomes([keyed, trusted]);
        return {
            files: stated.flatMap(([, files]) => Record.toEntries(files)),
            blocks: Array.make<[Directives, ...Directives[]]>(
                Record.fromEntries([{ Host: name, ...Record.getSomes({ HostName: Option.map(host, Host.formatHost), User: user, Port: Option.map(port, String) }) }, ...stated.map(([directives]) => directives)].flatMap((directives: Directives) => Record.toEntries(directives))),
                ...stated.flatMap((rendered) => rendered[2] ?? []),
            ),
        };
    });
    const [[main, ...repeated], ...hops] = Array.map(endpoints, ({ blocks }) => blocks);
    const through = Match.valueTags(route, {
        Direct: () => ({}),
        Jump: ({ hops: jumps }) => ({ ProxyJump: jumps.map(({ name }) => name).join(',') }),
        ProxyCommand: ({ command }) => ({ ProxyCommand: Result.match(CommandLine.join(command), { onFailure: () => '', onSuccess: (line) => (line.toLowerCase() === 'none' ? `'${line}'` : line.replaceAll('%', '%%')) }) }),
    });
    const text = [
        { ...main, ...through, ControlMaster: 'auto', ControlPath: [control], ...Record.getSomes({ ControlPersist: Option.map(persist, (kept) => `${Duration.toSeconds(kept)}`) }) },
        ...repeated,
        ...hops.flat(),
        {
            Host: '*',
            BatchMode: 'yes',
            ExitOnForwardFailure: 'yes',
            RemoteCommand: 'none',
            SessionType: 'default',
            StreamLocalBindUnlink: 'yes',
            ...(compression && { Compression: 'yes' }),
            ...Record.getSomes({ ConnectTimeout: Option.map(timeout, (limit) => `${Duration.toSeconds(limit)}`), ServerAliveInterval: Option.map(keepalive, ({ interval }) => `${Duration.toSeconds(interval)}`), ServerAliveCountMax: Option.map(keepalive, ({ count }) => `${count}`) }),
            ...(included.length > 0 && { Include: [...included] }),
            ControlPersist: PERSIST,
        },
    ]
        .reduce((document, block) => document.append(block), new SSHConfig())
        .toString();
    const config = `${state}config`;
    return { config, control, files: [...endpoints.flatMap(({ files }) => files), [config, text] as const] };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshClient };
