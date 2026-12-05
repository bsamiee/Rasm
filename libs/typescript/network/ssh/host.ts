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

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxInt32 = 2_147_483_647;
const sunPath: Partial<Record.ReadonlyRecord<NodeJS.Platform, number>> = { darwin: 104, linux: 108 };
const positiveIntPattern = /^[1-9]\d*$/u;
const durationTokenPattern = /(?<amount>\d+)(?<unit>[smhdw])?/giu;
const durationUnits: Record.ReadonlyRecord<string, (amount: number) => Duration.Duration> = {
    s: Duration.seconds,
    m: Duration.minutes,
    h: Duration.hours,
    d: Duration.days,
    w: Duration.weeks,
};
const jumpTargetPattern = /^(?:\[(?<bracketed>[^@[\]\r\n\0]+)\](?::(?<bracketPort>\d+))?|(?<host>[^@:[\]\r\n\0]+)(?::(?<port>\d+))?|(?<ipv6>[^@:[\]/\r\n\0]*:[^@:[\]/\r\n\0]*:[^@:[\]/\r\n\0]*))$/u;

// --- [MODELS] --------------------------------------------------------------------------

const ConfigToken = Schema.NonEmptyString.check(Schema.isPattern(/^(?![#=~])[^\0\n\r"'\\%$\p{Cs}]+$/u));
const PositivePort = Schema.Port.check(Schema.isGreaterThan(0));
const Seconds = Schema.DurationFromMillis.check(Schema.makeFilter(flow(Duration.toSeconds, Number.isInteger), { expected: 'whole seconds' }), Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.seconds(1), maximum: Duration.seconds(maxInt32) }));
const address = {
    host: Schema.Union([Schema.IpAddressFromString, Schema.DomainNameFromString]),
    port: Schema.OptionFromOptionalKey(PositivePort),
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
    ProxyCommand: { command: Schema.NonEmptyArray(Schema.NonEmptyString.check(Schema.isPattern(/^[^\0\n\r\p{Cs}]+$/u))) },
});
class Host extends Schema.Class<Host, { readonly brand: unique symbol }>('Host')({
    ...endpoint,
    route: Route.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ _tag: 'Direct' as const, preferred: [] }))),
    persist: Seconds.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Duration.minutes(5)))),
    keepalive: Schema.OptionFromOptionalKey(Schema.Struct({ interval: Seconds, count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: maxInt32 })) })),
    timeout: Schema.OptionFromOptionalKey(Seconds),
    compression: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    shell: Schema.Literals(['posix', 'powershell']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('posix'))),
}) {
    // --- [CONSTANTS]

    static readonly configToken = ConfigToken;

    // --- [CONSTRUCTORS]

    static readonly fromConfigText = Effect.fn('Host.fromConfigText')(function* (alias: string, options: ConfigOptions & { readonly text: string }) {
        const home = options.home ?? (yield* Effect.try({ try: homedir, catch: SshError.of({ _tag: 'Protocol', detail: 'unable to resolve home directory' }, alias) }));
        const osUser = options.defaultUser ?? readOsUser();
        const defaultUser = osUser !== undefined && String.isNonEmpty(osUser) ? osUser : yield* Config.NonEmptyString('USER').pipe(Effect.orElseSucceed(() => 'root'));
        const parsed = yield* Effect.try({ try: () => stripCanonicalize(SSHConfig.parse(options.text)), catch: SshError.of({ _tag: 'Protocol', detail: 'invalid ssh config' }, alias) });
        const computed = yield* computeConfig(parsed, { Host: alias });
        const { endpoint: base, tokens } = buildEndpointFromComputed(alias, computed, home, defaultUser, options.trust);
        const route = yield* resolveRoute(parsed, alias, computed, home, defaultUser, tokens);
        const persist = parseOpenSshDuration(computed['controlpersist']?.[0]);
        const timeout = parseOpenSshDuration(computed['connecttimeout']?.[0]);
        const aliveInterval = parseOpenSshDuration(computed['serveraliveinterval']?.[0]);
        const aliveCount = parsePositiveInt(computed['serveralivecountmax']?.[0]) ?? 3;
        return yield* Schema.decodeEffect(Host)({
            ...base,
            route,
            ...(persist === undefined ? {} : { persist }),
            ...(timeout === undefined ? {} : { timeout }),
            ...(aliveInterval === undefined ? {} : { keepalive: { interval: aliveInterval, count: aliveCount } }),
            compression: computed['compression']?.[0]?.toLowerCase() === 'yes',
        });
    });

    static readonly fromConfig = Effect.fn('Host.fromConfig')(function* (alias: string, options?: ConfigOptions & { readonly path?: string | undefined }) {
        const home = options?.home ?? (options?.path === undefined ? yield* Effect.try({ try: homedir, catch: SshError.of({ _tag: 'Protocol', detail: 'unable to resolve home directory' }, alias) }) : undefined);
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const text = yield* fs.readFileString(options?.path ?? path.join(home ?? '', '.ssh', 'config'));
        return yield* Host.fromConfigText(alias, { ...options, ...(home === undefined ? {} : { home }), text });
    });

    // --- [FILES]

    configPath(path: Path.Path, folder: string) {
        return path.join(folder, this.name, 'config');
    }

    controlPath(path: Path.Path, folder: string) {
        return path.join(folder, this.name, 'control');
    }

    configFiles(path: Path.Path, folder: string): Result.Result<Record.ReadonlyRecord<string, string>, Cause.IllegalArgumentError> {
        const config = this.configPath(path, folder);
        const control = this.controlPath(path, folder);
        const hops = Route.matchOrElse(this.route, { Jump: ({ hops: routeHops }) => routeHops }, () => []);
        const allEndpoints = Array.prepend(hops, this);
        const validated = Result.gen(this, function* () {
            if (Option.isNone(Schema.decodeOption(ConfigToken)(folder))) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`folder: ${folder} contains disallowed characters`));
            }
            const limit = yield* Result.fromNullishOr(sunPath[process.platform], () => new Cause.IllegalArgumentError(`platform: ${process.platform} unsupported, expected ${Struct.keys(sunPath).join(', ')}`));
            const maxBytes = limit - 18;
            const controlBytes = Buffer.byteLength(control);
            if (controlBytes > maxBytes) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`control path: ${controlBytes} bytes exceeds ${maxBytes}-byte limit`));
            }
            const names = allEndpoints.map(({ name }) => name.toLowerCase());
            if (new Set(names).size !== names.length) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`endpoints: duplicate host name in ${names.join(', ')}`));
            }
            if (Array.isReadonlyArrayNonEmpty(hops) && Result.getOrUndefined(CommandLine.quote(config)) !== config) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`config path: ${config} requires quoting for ProxyJump`));
            }
            return yield* Route.match(this.route, {
                Direct: () => Result.succeed<Record.ReadonlyRecord<string, string>>({}),
                Jump: ({ hops: routeHops }) => Result.succeed<Record.ReadonlyRecord<string, string>>({ ProxyJump: routeHops.map(({ name }) => name).join(',') }),
                ProxyCommand: ({ command }) =>
                    pipe(
                        CommandLine.join(command, { format: 'posix' }),
                        Result.mapError(() => new Cause.IllegalArgumentError('proxy command contains invalid characters')),
                        Result.map((line): Record.ReadonlyRecord<string, string> => ({ ProxyCommand: /^none$/iu.test(line) ? `'${line}'` : line.replaceAll('%', '%%') })),
                    ),
            });
        });
        if (Result.isFailure(validated)) {
            return validated;
        }
        const known = path.join(folder, this.name, 'known_hosts');
        const tofu = path.join(folder, this.name, 'tofu_hosts');
        const endpoints = Array.map(allEndpoints, (entry) => ({
            entry,
            agent: entry === this ? path.join(folder, this.name, 'agent.pub') : path.join(folder, this.name, 'hops', `${entry.name}.pub`),
        }));
        const blocks = Array.map(endpoints, ({ entry: { name, user, identity, trust, host, port }, agent }) => ({
            Host: name,
            HostName: Address.formatHost(host),
            User: user,
            ...Record.getSomes({ Port: Option.map(port, globalThis.String) }),
            ...Host.fields.identity.match(identity, {
                Key: ({ file, certificate }) => ({ IdentityFile: file, ...Record.getSomes({ CertificateFile: certificate }), IdentitiesOnly: 'yes', IdentityAgent: 'none' }),
                Agent: ({ socket, key, forwarded }) => ({
                    IdentityFile: Option.isSome(key) ? agent : 'none',
                    ...Record.getSomes({ IdentityAgent: socket, IdentitiesOnly: Option.as(key, 'yes') }),
                    ...(forwarded ? { ForwardAgent: [Option.getOrUndefined(socket) ?? 'yes'] } : {}),
                }),
                None: () => ({ IdentityFile: 'none', IdentityAgent: 'none' }),
            }),
            ...Trust.matchOrElse(
                trust,
                {
                    KnownHosts: ({ files }) => ({ UserKnownHostsFile: [...files], StrictHostKeyChecking: 'yes' }),
                    AcceptNew: ({ knownHosts }) => ({ ...(Option.isNone(knownHosts) ? { HostKeyAlias: name } : {}), UserKnownHostsFile: [Option.getOrUndefined(knownHosts) ?? tofu], StrictHostKeyChecking: 'accept-new' }),
                },
                () => ({ HostKeyAlias: name }),
            ),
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
            { ...Array.headNonEmpty(blocks), ...validated.success, ControlMaster: 'auto', ControlPath: [control], ControlPersist: `${Duration.toSeconds(this.persist)}` },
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
        return Result.succeed({ ...(needsKnownFile ? { [known]: knownHosts } : {}), [config]: configText, ...agentKeys });
    }

    // --- [COMMANDS]

    masterCommands(path: Path.Path, folder: string): Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<string>> {
        const config = this.configPath(path, folder);
        const preferred = Route.matchOrElse(this.route, { Direct: ({ preferred: candidates }) => candidates }, () => []);
        return Array.append(
            preferred.map(({ host, port, timeout }) => Array.make('ssh', '-F', config, '-o', `HostName=${Address.formatHost(host)}`, ...Option.match(port, { onNone: () => [], onSome: (value) => ['-o', `Port=${value}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(timeout)}`, '--', this.name, 'exit')),
            Array.make('ssh', '-F', config, '--', this.name, 'exit'),
        );
    }

    command(path: Path.Path, folder: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, sendEnv: readonly string[] = []): Result.Result<Array.NonEmptyReadonlyArray<string>, CommandLine.CommandLineError> {
        const flags = Array.isReadonlyArrayNonEmpty(sendEnv) ? ['-S', 'none', ...sendEnv.flatMap((name) => ['-o', `SendEnv=${name}`])] : [];
        return Result.map(CommandLine.join(words, { format: this.shell }), (line) => Array.make('ssh', '-F', this.configPath(path, folder), ...flags, '--', this.name, line));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readOsUser = UndefinedOr.liftThrowable(() => userInfo().username);
const stripCanonicalize = (config: SSHConfig): SSHConfig =>
    new SSHConfig(...Array.filterMap(config, (line) => (line.type === LineType.DIRECTIVE && line.param.toLowerCase() === 'canonicalizehostname' ? Result.failVoid : Result.succeed(line.type === LineType.DIRECTIVE && 'config' in line ? { ...line, config: stripCanonicalize(line.config) } : line))));
const computeConfig = (config: SSHConfig, query: { readonly Host: string; readonly User?: string | undefined }) =>
    Effect.try({
        try: () => Record.map(config.compute(query.User === undefined ? { Host: query.Host } : { Host: query.Host, User: query.User }, { ignoreCase: true, matchExec: false }), Array.ensure),
        catch: SshError.of({ _tag: 'Protocol', detail: 'ssh config evaluation failed' }, query.Host),
    });
const expandTokens = (value: string, tokens: { readonly home: string; readonly localUser: string; readonly remoteUser: string; readonly host: string; readonly alias: string; readonly port: number }) => {
    const expanded = value === '~' || value.startsWith('~/') ? `${tokens.home}${value.slice(1)}` : value;
    const table: Record.ReadonlyRecord<string, string> = { '%': '%', d: tokens.home, u: tokens.localUser, r: tokens.remoteUser, h: tokens.host, n: tokens.alias, p: `${tokens.port}` };
    return expanded.replaceAll(/%(?<key>[%durhnp])/gu, (_, key: string) => table[key] ?? `%${key}`);
};
const parsePositiveInt = (value: string | undefined) => (value !== undefined && positiveIntPattern.test(value) ? Number(value) : undefined);
const parsePort = (value: string) => {
    const port = parsePositiveInt(value);
    return Schema.is(PositivePort)(port) ? port : undefined;
};
const parseOpenSshDuration = (value: string | undefined) => {
    if (value === undefined) {
        return;
    }
    const trimmed = value.trim();
    if (!/^(?:\d+[smhdw])*\d+[smhdw]?$/iu.test(trimmed)) {
        return;
    }
    const duration = trimmed.matchAll(durationTokenPattern).reduce((total, [, amount, unit]) => Duration.sum(total, (durationUnits[(unit ?? 's').toLowerCase()] ?? Duration.seconds)(Number(amount))), Duration.zero);
    return Duration.isPositive(duration) && Duration.isLessThanOrEqualTo(duration, Duration.seconds(maxInt32)) ? Duration.toMillis(duration) : undefined;
};
const resolveIdentity = (computed: Record.ReadonlyRecord<string, readonly string[]>, tokens: Parameters<typeof expandTokens>[1]): (typeof Endpoint.Encoded)['identity'] => {
    const keyFile = (computed['identityfile'] ?? []).find((entry) => entry.toLowerCase() !== 'none' && !entry.endsWith('.pub'));
    const certFile = (computed['certificatefile'] ?? []).find((entry) => entry.toLowerCase() !== 'none');
    const agent = computed['identityagent']?.[0];
    const agentNone = agent?.toLowerCase() === 'none';
    const forwardDirective = computed['forwardagent']?.[0];
    if (keyFile !== undefined && (agent === undefined || agentNone)) {
        return { _tag: 'Key', file: expandTokens(keyFile, tokens), ...(certFile === undefined ? {} : { certificate: expandTokens(certFile, tokens) }) };
    }
    if (agentNone) {
        return { _tag: 'None' };
    }
    const agentSocket = agent !== undefined && agent !== 'SSH_AUTH_SOCK' ? agent : undefined;
    const forwardSocket = forwardDirective !== undefined && !['yes', 'no', 'ssh_auth_sock'].includes(forwardDirective.toLowerCase()) ? forwardDirective : undefined;
    const rawSocket = agentSocket ?? forwardSocket;
    return { _tag: 'Agent', ...(rawSocket === undefined ? {} : { socket: expandTokens(rawSocket, tokens) }), forwarded: forwardDirective !== undefined && forwardDirective.toLowerCase() !== 'no' };
};
const buildEndpointFromComputed = (alias: string, computed: Record.ReadonlyRecord<string, readonly string[]>, home: string, defaultUser: string, trustOverride: typeof Trust.Encoded | undefined, overrides?: { readonly user?: string | undefined; readonly port?: number | undefined }) => {
    const rawHost = computed['hostname']?.[0] ?? alias;
    const user = overrides?.user ?? computed['user']?.[0] ?? defaultUser;
    const rawPort = computed['port']?.[0];
    const port = overrides?.port ?? (rawPort === undefined ? undefined : parsePort(rawPort));
    const host = expandTokens(rawHost, { home, localUser: defaultUser, remoteUser: user, host: alias, alias, port: port ?? 22 });
    const tokens = { home, localUser: defaultUser, remoteUser: user, host, alias, port: port ?? 22 };
    const slug = alias
        .toLowerCase()
        .replaceAll(/[^a-z0-9-]+/gu, '-')
        .replaceAll(/^-+|-+$/gu, '');
    const name = Result.isSuccess(Address.domainNameFromString(alias)) ? alias : `host-${String.isNonEmpty(slug) ? slug : 'target'}`;
    const knownFiles = (computed['userknownhostsfile'] ?? []).filter((entry) => String.isNonEmpty(entry) && entry.toLowerCase() !== 'none').map((entry) => expandTokens(entry, tokens));
    const trust: typeof Trust.Encoded =
        trustOverride ??
        (computed['stricthostkeychecking']?.[0]?.toLowerCase() === 'accept-new' ? { _tag: 'AcceptNew', ...(knownFiles[0] === undefined ? {} : { knownHosts: knownFiles[0] }) } : { _tag: 'KnownHosts', files: Array.isReadonlyArrayNonEmpty(knownFiles) ? knownFiles : [`${home.replace(/\/+$/u, '')}/.ssh/known_hosts`] });
    return {
        endpoint: { name, host, ...(port === undefined ? {} : { port }), user, identity: resolveIdentity(computed, tokens), trust } satisfies typeof Endpoint.Encoded,
        tokens,
    };
};
const resolveRoute = Effect.fnUntraced(function* (config: SSHConfig, alias: string, computed: Record.ReadonlyRecord<string, readonly string[]>, home: string, defaultUser: string, tokens: Parameters<typeof expandTokens>[1]): Effect.fn.Return<typeof Route.Encoded, SshError> {
    const proxyJump = computed['proxyjump']?.[0];
    if (proxyJump !== undefined && proxyJump.toLowerCase() !== 'none') {
        const hops = yield* resolveHops(config, proxyJump.split(','), home, defaultUser, HashSet.make(alias.toLowerCase()));
        return Array.isReadonlyArrayNonEmpty(hops) ? { _tag: 'Jump', hops } : yield* SshError.of({ _tag: 'Protocol', detail: `empty ProxyJump ${proxyJump}` }, alias)();
    }
    const proxyCommand = computed['proxycommand']?.[0];
    if (proxyCommand !== undefined && proxyCommand.toLowerCase() !== 'none') {
        const trimmed = expandTokens(proxyCommand, tokens).trim();
        const fallback = Array.make('sh', '-c', trimmed);
        const command = /[\n\r]/u.test(trimmed)
            ? fallback
            : pipe(
                  CommandLine.template(Object.assign([trimmed], { raw: [trimmed] })),
                  Result.map(Array.filter(Predicate.isString)),
                  Result.flatMap((words) => (Array.isReadonlyArrayNonEmpty(words) ? Result.succeed(words) : Result.fail(trimmed))),
                  Result.getOrElse(() => fallback),
              );
        return { _tag: 'ProxyCommand', command };
    }
    return { _tag: 'Direct', preferred: [] };
});
const resolveHops = (config: SSHConfig, specs: readonly string[], home: string, defaultUser: string, visited: HashSet.HashSet<string>): Effect.Effect<readonly (typeof Endpoint.Encoded)[], SshError> =>
    Effect.reduce(
        specs,
        () => ({ hops: Array.empty<typeof Endpoint.Encoded>(), seen: visited }),
        Effect.fnUntraced(function* (acc, rawSpec: string, index: number) {
            const stripped = rawSpec.trim().replace(/^ssh:\/\//iu, '');
            const at = stripped.lastIndexOf('@');
            const user = at === -1 ? undefined : stripped.slice(0, at);
            if (user !== undefined && (!String.isNonEmpty(user) || /[\r\n\0]/u.test(user))) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `invalid ProxyJump ${rawSpec}` }, rawSpec)();
            }
            const hostPort = at === -1 ? stripped : stripped.slice(at + 1);
            const groups = jumpTargetPattern.exec(hostPort)?.groups;
            const target = groups?.['bracketed'] ?? groups?.['host'] ?? groups?.['ipv6'];
            if (groups === undefined || target === undefined) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `invalid ProxyJump ${rawSpec}` }, rawSpec)();
            }
            const rawPort = groups['bracketPort'] ?? groups['port'];
            const port = rawPort === undefined ? undefined : parsePort(rawPort);
            if (rawPort !== undefined && port === undefined) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `invalid port in ProxyJump ${rawSpec}` }, rawSpec)();
            }
            const key = target.toLowerCase();
            if (HashSet.has(acc.seen, key)) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `ProxyJump cycle at ${target}` }, target)();
            }
            const nextSeen = HashSet.add(acc.seen, key);
            const computed = yield* computeConfig(config, { Host: target, User: user });
            const rawNested = index === 0 ? computed['proxyjump']?.[0] : undefined;
            const nested = rawNested !== undefined && rawNested.toLowerCase() !== 'none' ? yield* resolveHops(config, rawNested.split(','), home, defaultUser, nextSeen) : [];
            const { endpoint: entry } = buildEndpointFromComputed(target, computed, home, defaultUser, undefined, { user, port });
            return { hops: [...acc.hops, ...nested, entry], seen: nested.reduce((set, hop) => HashSet.add(set, hop.name.toLowerCase()), nextSeen) };
        }),
    ).pipe(Effect.map(({ hops }) => hops));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
