import { userInfo } from 'node:os';
import { Array, Duration, Effect, flow, HashSet, Option, pipe, Predicate, Record, Result, Schema, String, UndefinedOr } from 'effect';
import * as Net from 'effect/net';
import { CommandLine } from 'effect/process';
import { LineType, SSHConfig } from 'ssh-config';
import { SshError } from '#/error';
import { SshKey } from '#/key';

// --- [TYPES] ---------------------------------------------------------------------------

type EncodedTrust = typeof Trust.Encoded;
type EncodedEndpoint = typeof Endpoint.Encoded;

interface TokenValues {
    readonly home: string;
    readonly localUser: string;
    readonly remoteUser: string;
    readonly host: string;
    readonly alias: string;
    readonly port: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxInt32 = 2_147_483_647;
const positiveIntPattern = /^[1-9]\d*$/u;
const durationPattern = /^(?:\d+[smhdw])*\d+[smhdw]?$/iu;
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
const Identity = Schema.TaggedUnion({
    Key: { file: ConfigToken, certificate: Schema.OptionFromOptionalKey(ConfigToken) },
    Agent: { socket: Schema.OptionFromOptionalKey(ConfigToken), key: Schema.OptionFromOptionalKey(SshKey.PublicKey), forwarded: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) },
    None: {},
});
const endpointFields = {
    name: Schema.DomainNameFromString,
    user: ConfigToken,
    identity: Identity,
    trust: Trust,
    ...address,
};
class Endpoint extends Schema.Opaque<Endpoint>()(Schema.Struct(endpointFields)) {}
const Route = Schema.TaggedUnion({
    Direct: { preferred: Schema.Array(Schema.Struct({ ...address, timeout: Seconds })) },
    Jump: { hops: Schema.NonEmptyArray(Endpoint) },
    ProxyCommand: { command: Schema.NonEmptyArray(Schema.NonEmptyString.check(Schema.isPattern(/^[^\0\n\r\p{Cs}]+$/u))) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readOsUser = UndefinedOr.liftThrowable(() => userInfo().username);

const stripCanonicalize = (config: SSHConfig): SSHConfig =>
    new SSHConfig(...Array.filterMap(config, (line) => (line.type === LineType.DIRECTIVE && line.param.toLowerCase() === 'canonicalizehostname' ? Result.failVoid : Result.succeed(line.type === LineType.DIRECTIVE && 'config' in line ? { ...line, config: stripCanonicalize(line.config) } : line))));

const compute = (config: SSHConfig, query: { readonly Host: string; readonly User?: string | undefined }) =>
    Effect.try({
        try: () => Record.map(config.compute(query.User === undefined ? { Host: query.Host } : { Host: query.Host, User: query.User }, { ignoreCase: true, matchExec: false }), Array.ensure),
        catch: SshError.of({ _tag: 'Protocol', detail: 'ssh config evaluation failed' }, query.Host),
    });

const expandTokens = (value: string, tokens: TokenValues) => {
    const expanded = value === '~' || value.startsWith('~/') ? `${tokens.home}${value.slice(1)}` : value;
    const table: Record.ReadonlyRecord<string, string> = { '%': '%', d: tokens.home, u: tokens.localUser, r: tokens.remoteUser, h: tokens.host, n: tokens.alias, p: `${tokens.port}` };
    return expanded.replaceAll(/%(?<key>[%durhnp])/gu, (_, key: string) => table[key] ?? `%${key}`);
};

const parsePositiveInt = (value: string | undefined) => (value !== undefined && positiveIntPattern.test(value) ? Number(value) : undefined);

const parsePort = (value: string) => {
    const port = parsePositiveInt(value);
    return Schema.is(PositivePort)(port) ? port : undefined;
};

const parseDuration = (value: string | undefined): number | undefined =>
    Option.fromUndefinedOr(value).pipe(
        Option.map(String.trim),
        Option.filter((trimmed) => durationPattern.test(trimmed)),
        Option.map((trimmed) => trimmed.matchAll(durationTokenPattern).reduce((total, [, amount, unit]) => Duration.sum(total, (durationUnits[(unit ?? 's').toLowerCase()] ?? Duration.seconds)(Number(amount))), Duration.zero)),
        Option.filter((duration) => Duration.isPositive(duration) && Duration.isLessThanOrEqualTo(duration, Duration.seconds(maxInt32))),
        Option.map(Duration.toMillis),
        Option.getOrUndefined,
    );

const resolveAgentIdentity = (agent: string | undefined, forwardDirective: string | undefined, tokens: TokenValues) => {
    const agentSocket = agent !== undefined && agent !== 'SSH_AUTH_SOCK' ? agent : undefined;
    const forwardSocket = forwardDirective !== undefined && !['yes', 'no', 'ssh_auth_sock'].includes(forwardDirective.toLowerCase()) ? forwardDirective : undefined;
    const rawSocket = agentSocket ?? forwardSocket;
    return { _tag: 'Agent' as const, ...(rawSocket === undefined ? {} : { socket: expandTokens(rawSocket, tokens) }), forwarded: forwardDirective !== undefined && forwardDirective.toLowerCase() !== 'no' };
};

const resolveIdentity = (computed: Record.ReadonlyRecord<string, readonly string[]>, tokens: TokenValues) => {
    const keyFile = (computed['identityfile'] ?? []).find((entry) => entry.toLowerCase() !== 'none' && !entry.endsWith('.pub'));
    const certFile = (computed['certificatefile'] ?? []).find((entry) => entry.toLowerCase() !== 'none');
    const agent = computed['identityagent']?.[0];
    const agentNone = agent?.toLowerCase() === 'none';
    const fallback = agentNone ? ({ _tag: 'None' as const } as const) : resolveAgentIdentity(agent, computed['forwardagent']?.[0], tokens);
    return keyFile !== undefined && (agent === undefined || agentNone) ? { _tag: 'Key' as const, file: expandTokens(keyFile, tokens), ...(certFile === undefined ? {} : { certificate: expandTokens(certFile, tokens) }) } : fallback;
};

const buildEndpoint = (alias: string, computed: Record.ReadonlyRecord<string, readonly string[]>, home: string, defaultUser: string, trustOverride: EncodedTrust | undefined, overrides?: { readonly user?: string | undefined; readonly port?: number | undefined }) => {
    const rawHost = computed['hostname']?.[0] ?? alias;
    const user = overrides?.user ?? computed['user']?.[0] ?? defaultUser;
    const rawPort = computed['port']?.[0];
    const port = overrides?.port ?? (rawPort === undefined ? undefined : parsePort(rawPort));
    const host = expandTokens(rawHost, { home, localUser: defaultUser, remoteUser: user, host: alias, alias, port: port ?? 22 });
    const tokens: TokenValues = { home, localUser: defaultUser, remoteUser: user, host, alias, port: port ?? 22 };
    const slug = alias
        .toLowerCase()
        .replaceAll(/[^a-z0-9-]+/gu, '-')
        .replaceAll(/^-+|-+$/gu, '');
    const name = Result.isSuccess(Net.Host.domainNameFromString(alias)) ? alias : `host-${String.isNonEmpty(slug) ? slug : 'target'}`;
    const knownFiles = (computed['userknownhostsfile'] ?? []).filter((entry) => String.isNonEmpty(entry) && entry.toLowerCase() !== 'none').map((entry) => expandTokens(entry, tokens));
    const trust: EncodedTrust =
        trustOverride ??
        (computed['stricthostkeychecking']?.[0]?.toLowerCase() === 'accept-new' ? { _tag: 'AcceptNew', ...(knownFiles[0] === undefined ? {} : { knownHosts: knownFiles[0] }) } : { _tag: 'KnownHosts', files: Array.isReadonlyArrayNonEmpty(knownFiles) ? knownFiles : [`${home.replace(/\/+$/u, '')}/.ssh/known_hosts`] });
    return {
        endpoint: { name, host, ...(port === undefined ? {} : { port }), user, identity: resolveIdentity(computed, tokens), trust } satisfies EncodedEndpoint,
        tokens,
    };
};

const parseJumpSpec = (rawSpec: string): Result.Result<{ readonly target: string; readonly user: string | undefined; readonly port: number | undefined }, SshError> =>
    Result.gen(function* () {
        const stripped = rawSpec.trim().replace(/^ssh:\/\//iu, '');
        const at = stripped.lastIndexOf('@');
        const user = at === -1 ? undefined : stripped.slice(0, at);
        const invalidJump = SshError.of({ _tag: 'Protocol', detail: `invalid ProxyJump ${rawSpec}` }, rawSpec);
        yield* user !== undefined && (!String.isNonEmpty(user) || /[\r\n\0]/u.test(user)) ? Result.fail(invalidJump()) : Result.void;
        const groups = jumpTargetPattern.exec(at === -1 ? stripped : stripped.slice(at + 1))?.groups;
        const target = yield* Result.fromNullishOr(groups?.['bracketed'] ?? groups?.['host'] ?? groups?.['ipv6'], invalidJump);
        const rawPort = groups?.['bracketPort'] ?? groups?.['port'];
        const port = rawPort === undefined ? undefined : yield* Result.fromNullishOr(parsePort(rawPort), SshError.of({ _tag: 'Protocol', detail: `invalid port in ProxyJump ${rawSpec}` }, rawSpec));
        return { target, user, port };
    });

const resolveHops = (config: SSHConfig, specs: readonly string[], home: string, defaultUser: string, visited: HashSet.HashSet<string>): Effect.Effect<readonly EncodedEndpoint[], SshError> =>
    Effect.reduce(
        specs,
        () => ({ hops: Array.empty<EncodedEndpoint>(), seen: visited }),
        Effect.fnUntraced(function* (acc, rawSpec: string, index: number) {
            const { target, user, port } = yield* Effect.fromResult(parseJumpSpec(rawSpec));
            const key = target.toLowerCase();
            yield* HashSet.has(acc.seen, key) ? SshError.of({ _tag: 'Protocol', detail: `ProxyJump cycle at ${target}` }, target)() : Effect.void;
            const nextSeen = HashSet.add(acc.seen, key);
            const computed = yield* compute(config, { Host: target, User: user });
            const rawNested = index === 0 ? computed['proxyjump']?.[0] : undefined;
            const nested = rawNested !== undefined && rawNested.toLowerCase() !== 'none' ? yield* resolveHops(config, rawNested.split(','), home, defaultUser, nextSeen) : [];
            const { endpoint: entry } = buildEndpoint(target, computed, home, defaultUser, undefined, { user, port });
            return { hops: [...acc.hops, ...nested, entry], seen: nested.reduce((set, hop) => HashSet.add(set, hop.name.toLowerCase()), nextSeen) };
        }),
    ).pipe(Effect.map(({ hops }) => hops));

const parseProxyCommand = (raw: string, tokens: TokenValues): readonly [string, ...string[]] => {
    const trimmed = expandTokens(raw, tokens).trim();
    const fallback = Array.make('sh', '-c', trimmed);
    return /[\n\r]/u.test(trimmed)
        ? fallback
        : pipe(
              CommandLine.template(Object.assign([trimmed], { raw: [trimmed] })),
              Result.map(Array.filter(Predicate.isString)),
              Result.flatMap((words) => (Array.isReadonlyArrayNonEmpty(words) ? Result.succeed(words) : Result.fail(trimmed))),
              Result.getOrElse(() => fallback),
          );
};

const activeDirective = (value: string | undefined): string | undefined => (value !== undefined && value.toLowerCase() !== 'none' ? value : undefined);

const resolveRoute = Effect.fnUntraced(function* (config: SSHConfig, alias: string, computed: Record.ReadonlyRecord<string, readonly string[]>, home: string, defaultUser: string, tokens: TokenValues) {
    const proxyJump = activeDirective(computed['proxyjump']?.[0]);
    const proxyCommand = activeDirective(computed['proxycommand']?.[0]);
    const directOrCommand = proxyCommand === undefined ? ({ _tag: 'Direct' as const, preferred: [] } as const) : ({ _tag: 'ProxyCommand' as const, command: parseProxyCommand(proxyCommand, tokens) } as const);
    return proxyJump === undefined
        ? directOrCommand
        : yield* resolveHops(config, proxyJump.split(','), home, defaultUser, HashSet.make(alias.toLowerCase())).pipe(
              Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, SshError.of({ _tag: 'Protocol', detail: `empty ProxyJump ${proxyJump}` }, alias)),
              Effect.map((hops) => ({ _tag: 'Jump' as const, hops })),
          );
});

const parseText = (text: string, alias: string) => Effect.try({ try: () => stripCanonicalize(SSHConfig.parse(text)), catch: SshError.of({ _tag: 'Protocol', detail: 'invalid ssh config' }, alias) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const HostConfig = {
    maxInt32,
    ConfigToken,
    Seconds,
    Trust,
    Endpoint,
    endpointFields,
    Route,
    readOsUser,
    parseText,
    compute,
    buildEndpoint,
    resolveRoute,
    parseDuration,
    parsePositiveInt,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostConfig };
