import { homedir, userInfo } from 'node:os';
import process from 'node:process';
import { Array, Cause, Config, Duration, Effect, FileSystem, flow, Option, Path, pipe, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Host as Address } from 'effect/net';
import { CommandLine } from 'effect/process';
import { LineType, SSHConfig } from 'ssh-config';
import { SshError } from '#/error';
import { SshKey } from '#/key';

// --- [TYPES] ---------------------------------------------------------------------------

interface FromConfigBaseOptions {
    readonly home?: string | undefined;
    readonly defaultUser?: string | undefined;
    readonly trust?: typeof Trust.Encoded | undefined;
}
interface FromConfigTextOptions extends FromConfigBaseOptions {
    readonly text: string;
    readonly path?: never;
}
interface FromConfigFileOptions extends FromConfigBaseOptions {
    readonly path?: string | undefined;
    readonly text?: never;
}
type EndpointEncoded = typeof Endpoint.Encoded;

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxInt32 = 2_147_483_647;
const sunPath: Partial<Record.ReadonlyRecord<NodeJS.Platform, number>> = { darwin: 104, linux: 108 };
const defaultPersistMs = Duration.toMillis(Duration.minutes(5));
const positiveIntPattern = /^[1-9]\d*$/u;
const durationTokenPattern = /(?<amount>\d+)(?<unit>[smhdw])?/giu;
const durationUnits: Record.ReadonlyRecord<string, number> = { s: 1, m: 60, h: 3600, d: 86_400, w: 604_800 };
const shellMetaPattern = /[|&;<>()`$\n\r]/u;
const encoder = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

const ConfigToken = Schema.NonEmptyString.check(Schema.isPattern(/^(?![#=~])[^\0\n\r"'\\%$\p{Cs}]+$/u));
const CommandWord = Schema.NonEmptyString.check(Schema.isPattern(/^[^\0\n\r\p{Cs}]+$/u));
const Seconds = Schema.DurationFromMillis.check(Schema.makeFilter(flow(Duration.toSeconds, Number.isInteger), { expected: 'whole seconds' }), Schema.makeIsGreaterThan({ order: Duration.Order })(Duration.zero), Schema.makeIsLessThanOrEqualTo({ order: Duration.Order })(Duration.seconds(maxInt32)));
const address = {
    host: Schema.Union([Schema.IpAddressFromString, Schema.DomainNameFromString]),
    port: Schema.OptionFromOptionalKey(Schema.Port.check(Schema.isGreaterThan(0))),
};
const Trust = Schema.TaggedUnion({
    HostKeys: { keys: Schema.NonEmptyArray(SshKey.PublicKey) },
    Authority: { keys: Schema.NonEmptyArray(SshKey.PublicKey) },
    KnownHosts: { files: Schema.NonEmptyArray(ConfigToken) },
    AcceptNew: { knownHosts: Schema.OptionFromOptionalKey(ConfigToken) },
});
const endpoint = {
    name: Schema.DomainNameFromString,
    user: ConfigToken,
    identity: Schema.TaggedUnion({
        Key: { file: ConfigToken, certificate: Schema.OptionFromOptionalKey(ConfigToken) },
        Agent: { socket: Schema.OptionFromOptionalKey(ConfigToken), key: Schema.OptionFromOptionalKey(SshKey.PublicKey), forwarded: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) },
        None: {},
    }),
    trust: Trust,
    ...address,
};
const Endpoint = Schema.Struct(endpoint);
const Route = Schema.TaggedUnion({
    Direct: { preferred: Schema.Array(Schema.Struct({ ...address, timeout: Seconds })) },
    Jump: { hops: Schema.NonEmptyArray(Endpoint) },
    ProxyCommand: { command: Schema.NonEmptyArray(CommandWord) },
});
class Host extends Schema.Class<Host, { readonly brand: unique symbol }>('Host')({
    ...endpoint,
    route: Route.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ _tag: 'Direct' as const, preferred: [] }))),
    persist: Seconds.pipe(Schema.withDecodingDefaultKey(Effect.succeed(defaultPersistMs))),
    keepalive: Schema.OptionFromOptionalKey(Schema.Struct({ interval: Seconds, count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: maxInt32 })) })),
    timeout: Schema.OptionFromOptionalKey(Seconds),
    compression: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    shell: Schema.Literals(['posix', 'powershell']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('posix'))),
}) {
    // --- [CONSTRUCTORS]

    static readonly fromConfigText = Effect.fn('Host.fromConfigText')(function* (alias: string, options: FromConfigTextOptions) {
        const { home, defaultUser } = yield* resolveEnvironment(alias, options);
        const parsed = yield* parseSshConfig(options.text, alias);
        const resolved = yield* resolveAlias(parsed, alias, home, defaultUser, options.trust);
        return yield* Schema.decodeUnknownEffect(Host)(resolved);
    });

    static readonly fromConfig = Effect.fn('Host.fromConfig')(function* (alias: string, options?: FromConfigFileOptions) {
        const { home, defaultUser } = yield* resolveEnvironment(alias, options);
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const text = yield* fs.readFileString(options?.path ?? path.join(home, '.ssh', 'config'));
        const parsed = yield* parseSshConfig(text, alias);
        const resolved = yield* resolveAlias(parsed, alias, home, defaultUser, options?.trust);
        return yield* Schema.decodeUnknownEffect(Host)(resolved);
    });

    // --- [FILES]

    configPath(path: Path.Path, folder: string) {
        return path.join(folder, this.name, 'config');
    }

    controlPath(path: Path.Path, folder: string) {
        return path.join(folder, this.name, 'control');
    }

    configFiles(path: Path.Path, folder: string) {
        const config = this.configPath(path, folder);
        const control = this.controlPath(path, folder);
        const hops = Route.matchOrElse(this.route, { Jump: ({ hops: routeHops }) => routeHops }, () => []);
        return Result.gen(this, function* () {
            yield* pipe(
                Schema.decodeResult(ConfigToken)(folder),
                Result.mapError(() => new Cause.IllegalArgumentError(`folder: ${folder} contains disallowed characters`)),
            );
            const limit = yield* Result.fromNullishOr(sunPath[process.platform], () => new Cause.IllegalArgumentError(`platform: ${process.platform} unsupported, expected ${Struct.keys(sunPath).join(', ')}`));
            const bytes = encoder.encode(control).byteLength;
            const maxBytes = limit - 18;
            yield* bytes <= maxBytes ? Result.void : Result.fail(new Cause.IllegalArgumentError(`control path: ${bytes} bytes exceeds ${maxBytes}-byte limit`));
            const names = Array.prepend(hops, this).map(({ name }) => name.toLowerCase());
            yield* new Set(names).size === names.length ? Result.void : Result.fail(new Cause.IllegalArgumentError(`endpoints: duplicate host name in ${names.join(', ')}`));
            yield* Array.isReadonlyArrayNonEmpty(hops) && Result.getOrUndefined(CommandLine.quote(config)) !== config ? Result.fail(new Cause.IllegalArgumentError(`config path: ${config} requires quoting for ProxyJump`)) : Result.void;
            const proxyDirective = yield* Route.match(this.route, {
                Direct: () => Result.succeed<Record.ReadonlyRecord<string, string>>({}),
                Jump: ({ hops: routeHops }) => Result.succeed<Record.ReadonlyRecord<string, string>>({ ProxyJump: routeHops.map(({ name }) => name).join(',') }),
                ProxyCommand: ({ command }) =>
                    pipe(
                        CommandLine.join(command, { format: 'posix' }),
                        Result.mapError(() => new Cause.IllegalArgumentError('proxy command contains invalid characters')),
                        Result.map((line): Record.ReadonlyRecord<string, string> => ({ ProxyCommand: escapeProxyCommand(line) })),
                    ),
            });
            const known = path.join(folder, this.name, 'known_hosts');
            const tofu = path.join(folder, this.name, 'tofu_hosts');
            const endpoints = Array.map(Array.prepend(hops, this), (entry) => ({
                entry,
                agent: entry === this ? path.join(folder, this.name, 'agent.pub') : path.join(folder, this.name, 'hops', `${entry.name}.pub`),
            }));
            const blocks = Array.map(endpoints, ({ entry: { name, user, identity, trust, host, port }, agent }) => ({
                Host: name,
                HostName: Address.formatHost(host),
                User: user,
                ...(usesManagedAlias(trust) ? { HostKeyAlias: name } : {}),
                ...Record.getSomes({ Port: Option.map(port, (value) => `${value}`) }),
                ...formatIdentityBlock(identity, agent),
                ...formatTrustBlock(trust, tofu),
            }));
            const knownHosts = endpoints
                .flatMap(({ entry: { name, trust } }) =>
                    Trust.matchOrElse(
                        trust,
                        {
                            HostKeys: ({ keys }) => [`${name} ${keys.join(`\n${name} `)}\n`],
                            Authority: ({ keys }) => [`@cert-authority ${name} ${keys.join(`\n@cert-authority ${name} `)}\n`],
                        },
                        () => [],
                    ),
                )
                .join('');
            const needsKnownFile = endpoints.some(({ entry: { trust } }) => Trust.matchOrElse(trust, { HostKeys: () => true, Authority: () => true }, () => false));
            const configText = [
                { ...Array.headNonEmpty(blocks), ...proxyDirective, ControlMaster: 'auto', ControlPath: [control], ControlPersist: `${Duration.toSeconds(this.persist)}` },
                ...Array.tailNonEmpty(blocks),
                {
                    Host: '*',
                    UserKnownHostsFile: needsKnownFile ? [known] : 'none',
                    GlobalKnownHostsFile: 'none',
                    StrictHostKeyChecking: 'yes',
                    UpdateHostKeys: 'no',
                    BatchMode: 'yes',
                    ExitOnForwardFailure: 'yes',
                    StreamLocalBindUnlink: 'yes',
                    ...(this.compression ? { Compression: 'yes' } : {}),
                    ...Record.getSomes({
                        ConnectTimeout: Option.map(this.timeout, (timeout) => `${Duration.toSeconds(timeout)}`),
                        ServerAliveInterval: Option.map(this.keepalive, ({ interval }) => `${Duration.toSeconds(interval)}`),
                        ServerAliveCountMax: Option.map(this.keepalive, ({ count }) => `${count}`),
                    }),
                },
            ]
                .reduce((document, block) => document.append(block), new SSHConfig())
                .toString();
            const agentKeys = pipe(
                Record.fromIterableWith(endpoints, ({ entry: { identity }, agent }) => [agent, Host.fields.identity.matchOrElse(identity, { Agent: ({ key }) => key }, Option.none)]),
                Record.getSomes,
                Record.map((key) => `${key}\n`),
            );
            return { ...(needsKnownFile ? { [known]: knownHosts } : {}), [config]: configText, ...agentKeys };
        });
    }

    // --- [COMMANDS]

    masterCommands(path: Path.Path, folder: string) {
        const config = this.configPath(path, folder);
        const preferred = Route.matchOrElse(this.route, { Direct: ({ preferred: candidates }) => candidates }, () => []);
        return Array.append(
            preferred.map(({ host, port, timeout }) => Array.make('ssh', '-F', config, '-o', `HostName=${Address.formatHost(host)}`, ...Option.match(port, { onNone: () => [], onSome: (value) => ['-o', `Port=${value}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(timeout)}`, '--', this.name, 'exit')),
            Array.make('ssh', '-F', config, '--', this.name, 'exit'),
        );
    }

    command(path: Path.Path, folder: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, sendEnv: readonly string[] = []) {
        const flags = Array.isReadonlyArrayNonEmpty(sendEnv) ? ['-S', 'none', ...sendEnv.flatMap((name) => ['-o', `SendEnv=${name}`])] : [];
        return Result.map(CommandLine.join(words, { format: this.shell }), (line) => Array.make('ssh', '-F', this.configPath(path, folder), ...flags, '--', this.name, line));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readEnvUser = Effect.gen(function* () {
    const value = yield* Config.String('USER');
    return String.isNonEmpty(value) ? value : 'root';
}).pipe(Effect.orElseSucceed(() => 'root'));
const resolveEnvironment = Effect.fnUntraced(function* (alias: string, options?: FromConfigBaseOptions) {
    const home = options?.home ?? (yield* Effect.try({ try: homedir, catch: SshError.of({ _tag: 'Protocol', detail: 'unable to resolve home directory' }, alias) }));
    if (options?.defaultUser !== undefined) {
        return { home, defaultUser: options.defaultUser };
    }
    const osUser = yield* Effect.sync(() => Result.getOrUndefined(Result.try(() => userInfo().username)));
    if (osUser !== undefined && String.isNonEmpty(osUser)) {
        return { home, defaultUser: osUser };
    }
    return { home, defaultUser: yield* readEnvUser };
});
const stripCanonicalize = (config: SSHConfig): SSHConfig => {
    for (let index = config.length - 1; index >= 0; index -= 1) {
        const line = config[index];
        if (line !== undefined && line.type === LineType.DIRECTIVE) {
            if (line.param.toLowerCase() === 'canonicalizehostname') {
                config.splice(index, 1);
            } else if ('config' in line) {
                stripCanonicalize(line.config);
            }
        }
    }
    return config;
};
const parseSshConfig = (text: string, alias: string) =>
    Effect.try({
        try: () => stripCanonicalize(SSHConfig.parse(text)),
        catch: SshError.of({ _tag: 'Protocol', detail: 'invalid ssh config' }, alias),
    });
const computeConfig = (config: SSHConfig, query: string | { readonly Host: string; readonly User?: string | undefined }, alias: string) =>
    Effect.try({
        try: () => {
            if (Predicate.isString(query)) {
                return config.compute(query, { ignoreCase: true, matchExec: false });
            }
            return query.User === undefined ? config.compute({ Host: query.Host }, { ignoreCase: true, matchExec: false }) : config.compute({ Host: query.Host, User: query.User }, { ignoreCase: true, matchExec: false });
        },
        catch: SshError.of({ _tag: 'Protocol', detail: 'ssh config evaluation failed' }, alias),
    });
const escapeProxyCommand = (line: string) => {
    const escaped = line.replaceAll('%', '%%');
    return /^none$/iu.test(escaped) ? `'${escaped}'` : escaped;
};
const usesManagedAlias = (trust: Host['trust']) =>
    Trust.match(trust, {
        HostKeys: () => true,
        Authority: () => true,
        KnownHosts: () => false,
        AcceptNew: ({ knownHosts }) => Option.isNone(knownHosts),
    });
const formatIdentityBlock = (identity: Host['identity'], agent: string): Record.ReadonlyRecord<string, string | string[]> =>
    Host.fields.identity.match(identity, {
        Key: ({ file, certificate }) => ({ IdentityFile: file, ...Record.getSomes({ CertificateFile: certificate }), IdentitiesOnly: 'yes', IdentityAgent: 'none' }),
        Agent: ({ socket, key, forwarded }) => ({
            IdentityFile: Option.isSome(key) ? agent : 'none',
            ...Record.getSomes({
                IdentityAgent: socket,
                IdentitiesOnly: Option.as(key, 'yes'),
            }),
            ...(forwarded ? { ForwardAgent: [Option.getOrElse(socket, () => 'yes')] } : {}),
        }),
        None: () => ({ IdentityFile: 'none', IdentityAgent: 'none' }),
    });
const formatTrustBlock = (trust: Host['trust'], tofu: string): Record.ReadonlyRecord<string, string | string[]> =>
    Trust.match(trust, {
        HostKeys: () => ({}),
        Authority: () => ({}),
        KnownHosts: ({ files }) => ({ UserKnownHostsFile: [...files], StrictHostKeyChecking: 'yes' }),
        AcceptNew: ({ knownHosts }) => ({ UserKnownHostsFile: [Option.getOrElse(knownHosts, () => tofu)], StrictHostKeyChecking: 'accept-new' }),
    });
const expandHome = (value: string, home: string) => {
    if (value === '~') {
        return home;
    }
    return value.startsWith('~/') ? `${home}${value.slice(1)}` : value;
};
const expandTokens = (value: string, tokens: { readonly home: string; readonly localUser: string; readonly remoteUser: string; readonly host: string; readonly alias: string; readonly port: number }) =>
    expandHome(value, tokens.home).replaceAll(/%(?<key>[%durhnp])/gu, (_, key: string) => {
        const table: Record.ReadonlyRecord<string, string> = { '%': '%', d: tokens.home, u: tokens.localUser, r: tokens.remoteUser, h: tokens.host, n: tokens.alias, p: `${tokens.port}` };
        return table[key] ?? `%${key}`;
    });
const firstDirective = (computed: Record.ReadonlyRecord<string, string | string[]>, key: string): string | undefined => {
    const value = computed[key];
    return Predicate.isString(value) ? value : value?.[0];
};
const listDirective = (computed: Record.ReadonlyRecord<string, string | string[]>, key: string): readonly string[] => {
    const value = computed[key];
    if (value === undefined) {
        return [];
    }
    return Predicate.isString(value) ? [value] : value;
};
const parsePositiveInt = (value: string | undefined) => (value !== undefined && positiveIntPattern.test(value) ? Number(value) : undefined);
const parseOpenSshDuration = (value: string | undefined): number | undefined => {
    if (value === undefined) {
        return undefined;
    }
    const trimmed = value.trim();
    if (!/^(?:\d+[smhdw]?)+$/iu.test(trimmed)) {
        return undefined;
    }
    const seconds = [...trimmed.matchAll(durationTokenPattern)].reduce((total, [, amount, unit]) => total + Number(amount) * (durationUnits[(unit ?? 's').toLowerCase()] ?? 1), 0);
    return seconds > 0 && seconds <= maxInt32 ? seconds : undefined;
};
const sanitizeAlias = (alias: string) => {
    if (Result.isSuccess(Schema.decodeResult(Schema.DomainNameFromString)(alias))) {
        return alias;
    }
    const slug = alias
        .toLowerCase()
        .replaceAll(/[^a-z0-9-]+/gu, '-')
        .replaceAll(/^-+|-+$/gu, '');
    return `host-${String.isNonEmpty(slug) ? slug : 'target'}`;
};
const parseJumpSpec = (rawSpec: string): Result.Result<{ readonly user: string | undefined; readonly target: string; readonly port: number | undefined }, SshError> => {
    const trimmed = rawSpec.trim();
    const stripped = trimmed.toLowerCase().startsWith('ssh://') ? trimmed.slice(6) : trimmed;
    const at = stripped.lastIndexOf('@');
    const user = at === -1 ? undefined : stripped.slice(0, at);
    if (user !== undefined && !String.isNonEmpty(user)) {
        return Result.fail(SshError.of({ _tag: 'Protocol', detail: `empty user in ProxyJump ${rawSpec}` }, rawSpec)());
    }
    const hostPort = at === -1 ? stripped : stripped.slice(at + 1);
    if (hostPort.startsWith('[')) {
        const close = hostPort.indexOf(']');
        if (close === -1) {
            return Result.fail(SshError.of({ _tag: 'Protocol', detail: `unclosed bracket in ProxyJump ${rawSpec}` }, rawSpec)());
        }
        const host = hostPort.slice(1, close);
        const rest = hostPort.slice(close + 1);
        if (!String.isNonEmpty(host)) {
            return Result.fail(SshError.of({ _tag: 'Protocol', detail: `empty host in ProxyJump ${rawSpec}` }, rawSpec)());
        }
        if (rest.length === 0) {
            return Result.succeed({ user, target: host, port: undefined });
        }
        if (!rest.startsWith(':')) {
            return Result.fail(SshError.of({ _tag: 'Protocol', detail: `invalid ProxyJump suffix ${rawSpec}` }, rawSpec)());
        }
        const port = parsePositiveInt(rest.slice(1));
        return port !== undefined && port <= 65_535 ? Result.succeed({ user, target: host, port }) : Result.fail(SshError.of({ _tag: 'Protocol', detail: `invalid port in ProxyJump ${rawSpec}` }, rawSpec)());
    }
    const colon = hostPort.lastIndexOf(':');
    if (colon !== -1 && hostPort.indexOf(':') === colon) {
        const port = parsePositiveInt(hostPort.slice(colon + 1));
        if (port === undefined || port > 65_535) {
            return Result.fail(SshError.of({ _tag: 'Protocol', detail: `invalid port in ProxyJump ${rawSpec}` }, rawSpec)());
        }
        const target = hostPort.slice(0, colon);
        return String.isNonEmpty(target) ? Result.succeed({ user, target, port }) : Result.fail(SshError.of({ _tag: 'Protocol', detail: `empty host in ProxyJump ${rawSpec}` }, rawSpec)());
    }
    return String.isNonEmpty(hostPort) ? Result.succeed({ user, target: hostPort, port: undefined }) : Result.fail(SshError.of({ _tag: 'Protocol', detail: `empty host in ProxyJump ${rawSpec}` }, rawSpec)());
};
const tokenizeProxyCommand = (command: string): Array.NonEmptyReadonlyArray<string> => {
    const trimmed = command.trim();
    if (shellMetaPattern.test(trimmed)) {
        return ['sh', '-c', trimmed];
    }
    const parsed = CommandLine.template(Object.assign([trimmed], { raw: [trimmed] }));
    if (Result.isSuccess(parsed)) {
        const words = parsed.success.filter(Predicate.isString).filter(String.isNonEmpty);
        if (Array.isArrayNonEmpty(words)) {
            return words;
        }
    }
    return ['sh', '-c', trimmed];
};
const resolveAgentSocket = (agent: string | undefined, forwardDirective: string | undefined, tokens: Parameters<typeof expandTokens>[1]): Option.Option<string> => {
    if (agent !== undefined && agent.toLowerCase() !== 'none' && agent !== 'SSH_AUTH_SOCK') {
        return Option.some(expandTokens(agent, tokens));
    }
    if (forwardDirective !== undefined && !['yes', 'no', 'ssh_auth_sock'].includes(forwardDirective.toLowerCase())) {
        return Option.some(expandTokens(forwardDirective, tokens));
    }
    return Option.none();
};
const resolveIdentity = (computed: Record.ReadonlyRecord<string, string | string[]>, tokens: Parameters<typeof expandTokens>[1]): EndpointEncoded['identity'] => {
    const keyFile = listDirective(computed, 'identityfile').find((entry) => entry.toLowerCase() !== 'none');
    const certFile = listDirective(computed, 'certificatefile').find((entry) => entry.toLowerCase() !== 'none');
    const agent = firstDirective(computed, 'identityagent');
    const forwardDirective = firstDirective(computed, 'forwardagent');
    const forwarded = forwardDirective !== undefined && forwardDirective.toLowerCase() !== 'no';
    const agentSocket = resolveAgentSocket(agent, forwardDirective, tokens);
    if (keyFile !== undefined && (agent === undefined || agent.toLowerCase() === 'none') && !keyFile.endsWith('.pub')) {
        return { _tag: 'Key', file: expandTokens(keyFile, tokens), ...(certFile === undefined ? {} : { certificate: expandTokens(certFile, tokens) }) };
    }
    if (agent?.toLowerCase() === 'none') {
        return { _tag: 'None' };
    }
    return { _tag: 'Agent', ...Record.getSomes({ socket: agentSocket }), forwarded };
};
const resolveTrust = (computed: Record.ReadonlyRecord<string, string | string[]>, tokens: Parameters<typeof expandTokens>[1], trustOverride: typeof Trust.Encoded | undefined): typeof Trust.Encoded => {
    if (trustOverride !== undefined) {
        return trustOverride;
    }
    const knownFiles = listDirective(computed, 'userknownhostsfile')
        .filter((entry) => String.isNonEmpty(entry) && entry.toLowerCase() !== 'none')
        .map((entry) => expandTokens(entry, tokens));
    const defaultKnown = `${tokens.home.replace(/\/+$/u, '')}/.ssh/known_hosts`;
    if (firstDirective(computed, 'stricthostkeychecking')?.toLowerCase() === 'accept-new') {
        return { _tag: 'AcceptNew', ...(knownFiles[0] === undefined ? {} : { knownHosts: knownFiles[0] }) };
    }
    return Array.isReadonlyArrayNonEmpty(knownFiles) ? { _tag: 'KnownHosts', files: knownFiles } : { _tag: 'KnownHosts', files: [defaultKnown] };
};
const buildEndpointFromComputed = (
    alias: string,
    computed: Record.ReadonlyRecord<string, string | string[]>,
    home: string,
    defaultUser: string,
    trustOverride: typeof Trust.Encoded | undefined,
    overrides?: { readonly user?: string | undefined; readonly port?: number | undefined },
): { readonly endpoint: EndpointEncoded; readonly tokens: Parameters<typeof expandTokens>[1] } => {
    const rawHost = firstDirective(computed, 'hostname') ?? alias;
    const user = overrides?.user ?? firstDirective(computed, 'user') ?? defaultUser;
    const port = overrides?.port ?? parsePositiveInt(firstDirective(computed, 'port'));
    const host = expandTokens(rawHost, { home, localUser: defaultUser, remoteUser: user, host: alias, alias, port: port ?? 22 });
    const tokens = { home, localUser: defaultUser, remoteUser: user, host, alias, port: port ?? 22 };
    return {
        endpoint: { name: sanitizeAlias(alias), host, ...(port === undefined ? {} : { port }), user, identity: resolveIdentity(computed, tokens), trust: resolveTrust(computed, tokens, trustOverride) },
        tokens,
    };
};
const resolveHops = (config: SSHConfig, specs: readonly string[], home: string, defaultUser: string, visited: ReadonlySet<string>): Effect.Effect<readonly EndpointEncoded[], SshError> =>
    Effect.forEach(specs, (rawSpec, index) =>
        Effect.gen(function* () {
            const { user, target, port } = yield* Effect.fromResult(parseJumpSpec(rawSpec));
            const key = target.toLowerCase();
            if (visited.has(key)) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `ProxyJump cycle at ${target}` }, target)();
            }
            const nextVisited = new Set([...visited, key]);
            const computed = yield* computeConfig(config, { Host: target, User: user }, target);
            const nestedJump = index === 0 ? firstDirective(computed, 'proxyjump') : undefined;
            const nested = nestedJump !== undefined && nestedJump.toLowerCase() !== 'none' ? yield* resolveHops(config, nestedJump.split(','), home, defaultUser, nextVisited) : [];
            const { endpoint: entry } = buildEndpointFromComputed(target, computed, home, defaultUser, undefined, { user, port });
            return [...nested, entry];
        }),
    ).pipe(Effect.map(Array.flatten));
const resolveRoute = Effect.fnUntraced(function* (config: SSHConfig, computed: Record.ReadonlyRecord<string, string | string[]>, home: string, defaultUser: string, tokens: Parameters<typeof expandTokens>[1], visited: ReadonlySet<string>) {
    const proxyJump = firstDirective(computed, 'proxyjump');
    if (proxyJump !== undefined && proxyJump.toLowerCase() !== 'none') {
        return { _tag: 'Jump' as const, hops: yield* resolveHops(config, proxyJump.split(','), home, defaultUser, visited) };
    }
    const proxyCommand = firstDirective(computed, 'proxycommand');
    if (proxyCommand !== undefined && proxyCommand.toLowerCase() !== 'none') {
        return { _tag: 'ProxyCommand' as const, command: tokenizeProxyCommand(expandTokens(proxyCommand, tokens)) };
    }
    return { _tag: 'Direct' as const, preferred: [] };
});
const resolveAlias = Effect.fnUntraced(function* (config: SSHConfig, alias: string, home: string, defaultUser: string, trustOverride: typeof Trust.Encoded | undefined) {
    const computed = yield* computeConfig(config, alias, alias);
    const { endpoint: base, tokens } = buildEndpointFromComputed(alias, computed, home, defaultUser, trustOverride);
    const route = yield* resolveRoute(config, computed, home, defaultUser, tokens, new Set([alias.toLowerCase()]));
    const persistSeconds = parseOpenSshDuration(firstDirective(computed, 'controlpersist'));
    const timeoutSeconds = parseOpenSshDuration(firstDirective(computed, 'connecttimeout'));
    const aliveInterval = parseOpenSshDuration(firstDirective(computed, 'serveraliveinterval'));
    const aliveCount = parsePositiveInt(firstDirective(computed, 'serveralivecountmax')) ?? 3;
    const compression = firstDirective(computed, 'compression')?.toLowerCase() === 'yes';
    return {
        ...base,
        route,
        ...(persistSeconds === undefined ? {} : { persist: persistSeconds * 1000 }),
        ...(timeoutSeconds === undefined ? {} : { timeout: timeoutSeconds * 1000 }),
        ...(aliveInterval === undefined ? {} : { keepalive: { interval: aliveInterval * 1000, count: aliveCount } }),
        compression,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
