import { Buffer } from 'node:buffer';
import { homedir, userInfo } from 'node:os';
import process from 'node:process';
import { Array, Cause, Config, Duration, Effect, FileSystem, flow, HashSet, Option, Path, pipe, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Host as Address } from 'effect/net';
import { CommandLine } from 'effect/process';
import { LineType, SSHConfig } from 'ssh-config';
import { SshError } from '#/error';
import { SshKey } from '#/key';

// --- [TYPES] ---------------------------------------------------------------------------

interface ConfigOptions {
    readonly home?: string | undefined;
    readonly defaultUser?: string | undefined;
    readonly trust?: typeof Trust.Encoded | undefined;
}
type EndpointEncoded = typeof Endpoint.Encoded;

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxInt32 = 2_147_483_647;
const sunPath: Partial<Record.ReadonlyRecord<NodeJS.Platform, number>> = { darwin: 104, linux: 108 };
const defaultPersistMs = Duration.toMillis(Duration.minutes(5));
const positiveIntPattern = /^[1-9]\d*$/u;
const durationTokenPattern = /(?<amount>\d+)(?<unit>[smhdw])?/giu;
const durationUnits: Record.ReadonlyRecord<string, number> = { s: 1, m: 60, h: 3600, d: 86_400, w: 604_800 };
const shellMetaPattern = /[|&;<>()`$\\\n\r]/u;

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

    static readonly fromConfigText = Effect.fn('Host.fromConfigText')(function* (alias: string, options: ConfigOptions & { readonly text: string }) {
        const { home, defaultUser } = yield* resolveEnvironment(alias, options);
        return yield* decodeConfigText(alias, options.text, home, defaultUser, options.trust);
    });

    static readonly fromConfig = Effect.fn('Host.fromConfig')(function* (alias: string, options?: ConfigOptions & { readonly path?: string | undefined }) {
        const { home, defaultUser } = yield* resolveEnvironment(alias, options);
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const text = yield* fs.readFileString(options?.path ?? path.join(home, '.ssh', 'config'));
        return yield* decodeConfigText(alias, text, home, defaultUser, options?.trust);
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
            const maxBytes = limit - 18;
            const controlBytes = Buffer.byteLength(control);
            if (controlBytes > maxBytes) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`control path: ${controlBytes} bytes exceeds ${maxBytes}-byte limit`));
            }
            const names = Array.prepend(hops, this).map(({ name }) => name.toLowerCase());
            if (new Set(names).size !== names.length) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`endpoints: duplicate host name in ${names.join(', ')}`));
            }
            if (Array.isReadonlyArrayNonEmpty(hops) && Result.getOrUndefined(CommandLine.quote(config)) !== config) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`config path: ${config} requires quoting for ProxyJump`));
            }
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
            const needsKnownFile = String.isNonEmpty(knownHosts);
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

    masterCommands(path: Path.Path, folder: string): Array.NonEmptyArray<Array.NonEmptyArray<string>> {
        const config = this.configPath(path, folder);
        const preferred = Route.matchOrElse(this.route, { Direct: ({ preferred: candidates }) => candidates }, () => []);
        return Array.append(
            preferred.map(({ host, port, timeout }) => Array.make('ssh', '-F', config, '-o', `HostName=${Address.formatHost(host)}`, ...Option.match(port, { onNone: () => [], onSome: (value) => ['-o', `Port=${value}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(timeout)}`, '--', this.name, 'exit')),
            Array.make('ssh', '-F', config, '--', this.name, 'exit'),
        );
    }

    command(path: Path.Path, folder: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, sendEnv: readonly string[] = []): Result.Result<Array.NonEmptyArray<string>, CommandLine.CommandLineError> {
        const flags = Array.isReadonlyArrayNonEmpty(sendEnv) ? ['-S', 'none', ...sendEnv.flatMap((name) => ['-o', `SendEnv=${name}`])] : [];
        return Result.map(CommandLine.join(words, { format: this.shell }), (line) => Array.make('ssh', '-F', this.configPath(path, folder), ...flags, '--', this.name, line));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveEnvironment = Effect.fnUntraced(function* (alias: string, options?: ConfigOptions) {
    const home = options?.home ?? (yield* Effect.try({ try: homedir, catch: SshError.of({ _tag: 'Protocol', detail: 'unable to resolve home directory' }, alias) }));
    if (options?.defaultUser !== undefined) {
        return { home, defaultUser: options.defaultUser };
    }
    const osUser = UndefinedOr.liftThrowable(() => userInfo().username)();
    if (osUser !== undefined && String.isNonEmpty(osUser)) {
        return { home, defaultUser: osUser };
    }
    const envUser = yield* Config.option(Config.String('USER')).pipe(
        Effect.map((value) => Option.getOrElse(Option.filter(value, String.isNonEmpty), () => 'root')),
        Effect.orElseSucceed(() => 'root'),
    );
    return { home, defaultUser: envUser };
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
const decodeConfigText = Effect.fnUntraced(function* (alias: string, text: string, home: string, defaultUser: string, trust: typeof Trust.Encoded | undefined) {
    const parsed = yield* Effect.try({ try: () => stripCanonicalize(SSHConfig.parse(text)), catch: SshError.of({ _tag: 'Protocol', detail: 'invalid ssh config' }, alias) });
    const resolved = yield* resolveAlias(parsed, alias, home, defaultUser, trust);
    return yield* Schema.decodeUnknownEffect(Host)(resolved);
});
const computeConfig = (config: SSHConfig, query: string | { readonly Host: string; readonly User?: string | undefined }, alias: string) =>
    Effect.try({
        try: () => {
            if (Predicate.isString(query)) {
                return config.compute(query, { ignoreCase: true, matchExec: false });
            }
            return config.compute(query.User === undefined ? { Host: query.Host } : { Host: query.Host, User: query.User }, { ignoreCase: true, matchExec: false });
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
const expandTokens = (value: string, tokens: { readonly home: string; readonly localUser: string; readonly remoteUser: string; readonly host: string; readonly alias: string; readonly port: number }) => {
    const expanded = value === '~' || value.startsWith('~/') ? `${tokens.home}${value.slice(1)}` : value;
    const table: Record.ReadonlyRecord<string, string> = { '%': '%', d: tokens.home, u: tokens.localUser, r: tokens.remoteUser, h: tokens.host, n: tokens.alias, p: `${tokens.port}` };
    return expanded.replaceAll(/%(?<key>[%durhnp])/gu, (_, key: string) => table[key] ?? `%${key}`);
};
const isNone = (value: string) => value.toLowerCase() === 'none';
const firstDirective = (computed: Record.ReadonlyRecord<string, string | string[]>, key: string): string | undefined => {
    const value = computed[key];
    return Predicate.isString(value) ? value : value?.[0];
};
const activeDirective = (computed: Record.ReadonlyRecord<string, string | string[]>, key: string): string | undefined => {
    const value = firstDirective(computed, key);
    return value !== undefined && !isNone(value) ? value : undefined;
};
const listDirective = (computed: Record.ReadonlyRecord<string, string | string[]>, key: string): readonly string[] => {
    const value = computed[key];
    return value === undefined ? [] : Array.ensure(value);
};
const parsePositiveInt = (value: string | undefined) => (value !== undefined && positiveIntPattern.test(value) ? Number(value) : undefined);
const parsePort = (value: string) => {
    const port = parsePositiveInt(value);
    return port !== undefined && port <= 65_535 ? port : undefined;
};
const parseOpenSshDuration = (value: string | undefined): number | undefined => {
    if (value === undefined) {
        return undefined;
    }
    const trimmed = value.trim();
    if (!/^(?:\d+[smhdw]?)+$/iu.test(trimmed)) {
        return undefined;
    }
    const seconds = trimmed.matchAll(durationTokenPattern).reduce((total, [, amount, unit]) => total + Number(amount) * (durationUnits[(unit ?? 's').toLowerCase()] ?? 1), 0);
    return seconds > 0 && seconds <= maxInt32 ? seconds * 1000 : undefined;
};
const sanitizeAlias = (alias: string) => {
    if (Result.isSuccess(Address.domainNameFromString(alias))) {
        return alias;
    }
    const slug = alias
        .toLowerCase()
        .replaceAll(/[^a-z0-9-]+/gu, '-')
        .replaceAll(/^-+|-+$/gu, '');
    return `host-${String.isNonEmpty(slug) ? slug : 'target'}`;
};
const parseJumpSpec = (rawSpec: string): Result.Result<{ readonly user: string | undefined; readonly target: string; readonly port: number | undefined }, SshError> =>
    Result.gen(function* () {
        const fail = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, rawSpec)();
        const trimmed = rawSpec.trim();
        const stripped = trimmed.toLowerCase().startsWith('ssh://') ? trimmed.slice(6) : trimmed;
        const at = stripped.lastIndexOf('@');
        const user = at === -1 ? undefined : stripped.slice(0, at);
        if (user !== undefined && !String.isNonEmpty(user)) {
            return yield* Result.fail(fail(`empty user in ProxyJump ${rawSpec}`));
        }
        const hostPort = at === -1 ? stripped : stripped.slice(at + 1);
        if (hostPort.startsWith('[')) {
            const close = hostPort.indexOf(']');
            if (close === -1) {
                return yield* Result.fail(fail(`unclosed bracket in ProxyJump ${rawSpec}`));
            }
            const target = hostPort.slice(1, close);
            const rest = hostPort.slice(close + 1);
            if (!String.isNonEmpty(target)) {
                return yield* Result.fail(fail(`empty host in ProxyJump ${rawSpec}`));
            }
            if (rest.length === 0) {
                return { user, target, port: undefined };
            }
            if (!rest.startsWith(':')) {
                return yield* Result.fail(fail(`invalid ProxyJump suffix ${rawSpec}`));
            }
            const port = yield* Result.fromNullishOr(parsePort(rest.slice(1)), () => fail(`invalid port in ProxyJump ${rawSpec}`));
            return { user, target, port };
        }
        const colon = hostPort.lastIndexOf(':');
        if (colon !== -1 && hostPort.indexOf(':') === colon) {
            const port = yield* Result.fromNullishOr(parsePort(hostPort.slice(colon + 1)), () => fail(`invalid port in ProxyJump ${rawSpec}`));
            const target = hostPort.slice(0, colon);
            return String.isNonEmpty(target) ? { user, target, port } : yield* Result.fail(fail(`empty host in ProxyJump ${rawSpec}`));
        }
        return String.isNonEmpty(hostPort) ? { user, target: hostPort, port: undefined } : yield* Result.fail(fail(`empty host in ProxyJump ${rawSpec}`));
    });
const tokenizeProxyCommand = (command: string): Array.NonEmptyReadonlyArray<string> => {
    const trimmed = command.trim();
    if (shellMetaPattern.test(trimmed)) {
        return ['sh', '-c', trimmed];
    }
    const parsed = CommandLine.template(Object.assign([trimmed], { raw: [trimmed] }));
    if (Result.isSuccess(parsed)) {
        const words = parsed.success.filter(Predicate.isString);
        if (Array.isArrayNonEmpty(words)) {
            return words;
        }
    }
    return ['sh', '-c', trimmed];
};
const resolveAgentSocket = (agent: string | undefined, forwardDirective: string | undefined, tokens: Parameters<typeof expandTokens>[1]): Option.Option<string> => {
    if (agent !== undefined && !isNone(agent) && agent !== 'SSH_AUTH_SOCK') {
        return Option.some(expandTokens(agent, tokens));
    }
    if (forwardDirective !== undefined && !['yes', 'no', 'ssh_auth_sock'].includes(forwardDirective.toLowerCase())) {
        return Option.some(expandTokens(forwardDirective, tokens));
    }
    return Option.none();
};
const resolveIdentity = (computed: Record.ReadonlyRecord<string, string | string[]>, tokens: Parameters<typeof expandTokens>[1]): EndpointEncoded['identity'] => {
    const keyFile = listDirective(computed, 'identityfile').find((entry) => !isNone(entry) && !entry.endsWith('.pub'));
    const certFile = listDirective(computed, 'certificatefile').find(Predicate.not(isNone));
    const agent = firstDirective(computed, 'identityagent');
    const forwardDirective = firstDirective(computed, 'forwardagent');
    const forwarded = forwardDirective !== undefined && forwardDirective.toLowerCase() !== 'no';
    const agentSocket = resolveAgentSocket(agent, forwardDirective, tokens);
    if (keyFile !== undefined && (agent === undefined || isNone(agent))) {
        return { _tag: 'Key', file: expandTokens(keyFile, tokens), ...(certFile === undefined ? {} : { certificate: expandTokens(certFile, tokens) }) };
    }
    if (agent !== undefined && isNone(agent)) {
        return { _tag: 'None' };
    }
    return { _tag: 'Agent', ...Record.getSomes({ socket: agentSocket }), forwarded };
};
const resolveTrust = (computed: Record.ReadonlyRecord<string, string | string[]>, tokens: Parameters<typeof expandTokens>[1], trustOverride: typeof Trust.Encoded | undefined): typeof Trust.Encoded => {
    if (trustOverride !== undefined) {
        return trustOverride;
    }
    const knownFiles = listDirective(computed, 'userknownhostsfile')
        .filter((entry) => String.isNonEmpty(entry) && !isNone(entry))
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
    const rawPort = firstDirective(computed, 'port');
    const port = overrides?.port ?? (rawPort === undefined ? undefined : parsePort(rawPort));
    const host = expandTokens(rawHost, { home, localUser: defaultUser, remoteUser: user, host: alias, alias, port: port ?? 22 });
    const tokens = { home, localUser: defaultUser, remoteUser: user, host, alias, port: port ?? 22 };
    return {
        endpoint: { name: sanitizeAlias(alias), host, ...(port === undefined ? {} : { port }), user, identity: resolveIdentity(computed, tokens), trust: resolveTrust(computed, tokens, trustOverride) },
        tokens,
    };
};
const resolveHops = (config: SSHConfig, specs: readonly string[], home: string, defaultUser: string, visited: HashSet.HashSet<string>): Effect.Effect<readonly EndpointEncoded[], SshError> =>
    Effect.reduce(
        specs,
        () => ({ hops: [] as readonly EndpointEncoded[], seen: visited }),
        Effect.fnUntraced(function* (acc, rawSpec: string, index: number) {
            const { user, target, port } = yield* Effect.fromResult(parseJumpSpec(rawSpec));
            const key = target.toLowerCase();
            if (HashSet.has(acc.seen, key)) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `ProxyJump cycle at ${target}` }, target)();
            }
            const nextSeen = HashSet.add(acc.seen, key);
            const computed = yield* computeConfig(config, { Host: target, User: user }, target);
            const nestedJump = index === 0 ? activeDirective(computed, 'proxyjump') : undefined;
            const nested = nestedJump === undefined ? [] : yield* resolveHops(config, nestedJump.split(','), home, defaultUser, nextSeen);
            const { endpoint: entry } = buildEndpointFromComputed(target, computed, home, defaultUser, undefined, { user, port });
            return { hops: [...acc.hops, ...nested, entry], seen: nextSeen };
        }),
    ).pipe(Effect.map(({ hops }) => hops));
const resolveRoute = Effect.fnUntraced(function* (config: SSHConfig, computed: Record.ReadonlyRecord<string, string | string[]>, home: string, defaultUser: string, tokens: Parameters<typeof expandTokens>[1], visited: HashSet.HashSet<string>) {
    const proxyJump = activeDirective(computed, 'proxyjump');
    if (proxyJump !== undefined) {
        return { _tag: 'Jump' as const, hops: yield* resolveHops(config, proxyJump.split(','), home, defaultUser, visited) };
    }
    const proxyCommand = activeDirective(computed, 'proxycommand');
    if (proxyCommand !== undefined) {
        return { _tag: 'ProxyCommand' as const, command: tokenizeProxyCommand(expandTokens(proxyCommand, tokens)) };
    }
    return { _tag: 'Direct' as const, preferred: [] };
});
const resolveAlias = Effect.fnUntraced(function* (config: SSHConfig, alias: string, home: string, defaultUser: string, trustOverride: typeof Trust.Encoded | undefined) {
    const computed = yield* computeConfig(config, alias, alias);
    const { endpoint: base, tokens } = buildEndpointFromComputed(alias, computed, home, defaultUser, trustOverride);
    const route = yield* resolveRoute(config, computed, home, defaultUser, tokens, HashSet.make(alias.toLowerCase()));
    const persist = parseOpenSshDuration(firstDirective(computed, 'controlpersist'));
    const timeout = parseOpenSshDuration(firstDirective(computed, 'connecttimeout'));
    const aliveInterval = parseOpenSshDuration(firstDirective(computed, 'serveraliveinterval'));
    const aliveCount = parsePositiveInt(firstDirective(computed, 'serveralivecountmax')) ?? 3;
    const compression = firstDirective(computed, 'compression')?.toLowerCase() === 'yes';
    return {
        ...base,
        route,
        ...(persist === undefined ? {} : { persist }),
        ...(timeout === undefined ? {} : { timeout }),
        ...(aliveInterval === undefined ? {} : { keepalive: { interval: aliveInterval, count: aliveCount } }),
        compression,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
