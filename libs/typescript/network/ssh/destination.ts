import { Buffer } from 'node:buffer';
import { homedir, userInfo } from 'node:os';
import { posix } from 'node:path';
import process from 'node:process';
import { Array, Cause, Duration, Effect, Equal, FileSystem, flow, HashSet, Match, Option, Path, pipe, Predicate, Record, Redacted, Result, Schema, String, Struct } from 'effect';
import { Host } from 'effect/net';
import { CommandLine } from 'effect/process';
import { LineType, SSHConfig } from 'ssh-config';
import { SshError } from '#/errors';
import { SshKey } from '#/key';

// --- [VALUES] --------------------------------------------------------------------------

const maxInt32 = 2_147_483_647;
const sunPath: Partial<Record.ReadonlyRecord<NodeJS.Platform, number>> = { darwin: 104, linux: 108 };
const durationUnits: Record.ReadonlyRecord<string, (amount: number) => Duration.Duration> = { s: Duration.seconds, m: Duration.minutes, h: Duration.hours, d: Duration.days, w: Duration.weeks };
const jumpPattern = /^(?:(?<user>[^\0\n\r]+)@)?(?:\[(?<bracketed>[^\0\n\r@\[\]]+)\](?::(?<bracketPort>\d+))?|(?<host>[^\0\n\r:@\[\]]+)(?::(?<port>\d+))?|(?<ipv6>[^\0\n\r\/:@\[\]]*:[^\0\n\r\/:@\[\]]*:[^\0\n\r\/:@\[\]]*))$/v;

// --- [TYPES] ---------------------------------------------------------------------------

interface ConfigOptions {
    readonly home?: string | undefined;
    readonly defaultUser?: string | undefined;
    readonly trust?: typeof endpoint.trust.Encoded | undefined;
}

interface Lookup {
    readonly config: SSHConfig;
    readonly home: string;
    readonly localUser: string;
}

const ConfigToken = Schema.NonEmptyString.check(Schema.isPattern(/^(?![#=~])[^\p{Cs}\0\n\r"$%'\\]+$/v));
const PrivateKeyText = Schema.NonEmptyString.check(Schema.makeFilter((text) => String.hasNonWhitespace(text) && !text.includes('\0'), { expected: 'private key text' }));
const Secret = Schema.Union([Schema.RedactedFromValue(PrivateKeyText), Schema.Redacted(PrivateKeyText)]);
const PositivePort = Schema.Port.check(Schema.isGreaterThan(0));
const Seconds = Schema.DurationFromMillis.check(Schema.makeFilter(flow(Duration.toSeconds, Number.isInteger), { expected: 'whole seconds' }), Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.seconds(1), maximum: Duration.seconds(maxInt32) }));
const address = { host: Schema.Union([Schema.IpAddressFromString, Schema.DomainNameFromString]), port: Schema.OptionFromOptionalKey(PositivePort) };
const endpoint = {
    name: Schema.DomainNameFromString,
    user: ConfigToken,
    identity: Schema.TaggedUnion({
        Key: { file: ConfigToken, certificate: Schema.OptionFromOptionalKey(ConfigToken) },
        PrivateKey: { key: Secret, certificate: Schema.OptionFromOptionalKey(SshKey.PublicKey) },
        Agent: { socket: Schema.OptionFromOptionalKey(ConfigToken), key: Schema.OptionFromOptionalKey(SshKey.PublicKey), forwarded: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) },
        None: {},
    }),
    trust: Schema.TaggedUnion({ HostKeys: { keys: Schema.NonEmptyArray(SshKey.PublicKey) }, Authority: { keys: Schema.NonEmptyArray(SshKey.PublicKey) }, KnownHosts: { files: Schema.NonEmptyArray(ConfigToken) }, AcceptNew: { knownHosts: Schema.OptionFromOptionalKey(ConfigToken) } }),
    ...address,
};
const Route = Schema.TaggedUnion({ Direct: { preferred: Schema.Array(Schema.Struct({ ...address, timeout: Seconds })) }, Jump: { hops: Schema.NonEmptyArray(Schema.Struct(endpoint)) }, ProxyCommand: { command: Schema.NonEmptyArray(Schema.NonEmptyString.check(Schema.isPattern(/^[^\p{Cs}\0\n\r]+$/v))) } });

class Destination extends Schema.Class<Destination, { readonly brand: unique symbol }>('Destination')({
    ...endpoint,
    route: Route.pipe(Schema.withDecodingDefaultKey(Effect.succeed<typeof Route.Encoded>({ _tag: 'Direct', preferred: [] }))),
    persist: Seconds.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Duration.minutes(5)))),
    keepalive: Schema.OptionFromOptionalKey(Schema.Struct({ interval: Seconds, count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: maxInt32 })) })),
    timeout: Schema.OptionFromOptionalKey(Seconds),
    compression: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    shell: Schema.Literals(['posix', 'powershell']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('posix'))),
}) {
    static readonly ConfigToken = ConfigToken;

    static readonly fromConfigText = Effect.fn('Destination.fromConfigText')(function* (alias: string, options: ConfigOptions & { readonly text: string }) {
        const home = yield* resolveHome(alias, options.home);
        const localUser = yield* Option.fromUndefinedOr(options.defaultUser).pipe(Option.orElse(Option.liftThrowable(() => userInfo().username)), Option.filter(String.isNonEmpty), Effect.fromOption, Effect.mapError(SshError.from({ _tag: 'Protocol', detail: 'no user name for the current uid' }, alias)));
        const config = yield* Effect.try({ try: () => withoutCanonicalize(SSHConfig.parse(options.text)), catch: SshError.from({ _tag: 'Protocol', detail: 'invalid ssh config' }, alias) });
        const target = yield* resolveEndpoint({ config, home, localUser }, { alias, trust: options.trust });
        const route = yield* Match.value({ jumps: Array.head(target.directive('proxyjump')), line: Option.map(Array.head(target.directive('proxycommand')), (raw) => target.expand(raw).trim()) }).pipe(
            Match.withReturnType<Effect.Effect<typeof Route.Encoded, SshError>>(),
            Match.when({ jumps: Option.isSome }, ({ jumps }) =>
                Effect.map(resolveHops({ config, home, localUser }, jumps.value, HashSet.make(alias.toLowerCase())).pipe(Effect.map(Struct.get('hops')), Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, SshError.from({ _tag: 'Protocol', detail: `empty ProxyJump ${jumps.value}` }, alias))), (hops) => ({
                    _tag: 'Jump',
                    hops,
                })),
            ),
            Match.when({ line: Option.isSome }, ({ line }) =>
                Effect.succeed({
                    _tag: 'ProxyCommand',
                    command: pipe(
                        Result.liftPredicate(
                            line.value,
                            (text) => !/[\n\r]/v.test(text),
                            (text) => text,
                        ),
                        Result.flatMap((text) => CommandLine.template(Object.assign([text], { raw: [text] }))),
                        Result.map(Array.filter(Predicate.isString)),
                        Result.flatMap(Result.liftPredicate(Array.isReadonlyArrayNonEmpty<string>, () => line.value)),
                        Result.getOrElse(() => Array.make('sh', '-c', line.value)),
                    ),
                }),
            ),
            Match.orElse(() => Effect.succeed({ _tag: 'Direct', preferred: [] })),
        );
        const interval = target.seconds('serveraliveinterval');
        const persist = target.seconds('controlpersist');
        const timeout = target.seconds('connecttimeout');
        return yield* Schema.decodeEffect(Destination)({
            ...target.endpoint,
            route,
            ...(persist !== undefined && { persist }),
            ...(timeout !== undefined && { timeout }),
            ...(interval !== undefined && { keepalive: { interval, count: Option.getOrElse(positiveInt(target.directive('serveralivecountmax')[0]), () => 3) } }),
            compression: target.directive('compression')[0]?.toLowerCase() === 'yes',
        });
    });

    static readonly fromConfig = Effect.fn('Destination.fromConfig')(function* (alias: string, options: ConfigOptions & { readonly path?: string | undefined } = {}) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const home = yield* resolveHome(alias, options.home);
        const text = yield* fs.readFileString(options.path ?? path.join(home, '.ssh', 'config'));
        return yield* Destination.fromConfigText(alias, { ...options, home, text });
    });

    configPath(path: Path.Path, folder: string) {
        return path.join(folder, this.name, 'config');
    }

    controlPath(path: Path.Path, folder: string) {
        return path.join(folder, this.name, 'control');
    }

    configFiles(path: Path.Path, folder: string): Result.Result<Record.ReadonlyRecord<string, string>, Cause.IllegalArgumentError> {
        const home = path.join(folder, this.name);
        const config = this.configPath(path, folder);
        const control = this.controlPath(path, folder);
        const known = path.join(home, 'known_hosts');
        const endpoints = Array.prepend(
            Route.matchOrElse(this.route, { Jump: ({ hops }) => hops }, () => []),
            this,
        );
        return Result.gen(this, function* () {
            const limit = yield* Result.fromNullishOr(sunPath[process.platform], () => new Cause.IllegalArgumentError(`platform: ${process.platform} unsupported, expected ${Struct.keys(sunPath).join(', ')}`));
            yield* Result.liftPredicate(
                Buffer.byteLength(control),
                (bytes) => bytes <= limit - 18,
                (bytes) => new Cause.IllegalArgumentError(`control path: ${bytes} bytes exceeds ${limit - 18}-byte limit`),
            );
            yield* Result.liftPredicate(
                endpoints.map(({ name }) => name.toLowerCase()),
                (names) => new Set(names).size === names.length,
                (names) => new Cause.IllegalArgumentError(`endpoints: duplicate host name in ${names.join(', ')}`),
            );
            const routeFields = yield* Route.match(this.route, {
                Direct: () => Result.succeed<Record.ReadonlyRecord<string, string>>({}),
                Jump: ({ hops }) => (Result.getOrUndefined(CommandLine.quote(config)) === config ? Result.succeed({ ProxyJump: hops.map(({ name }) => name).join(',') }) : Result.fail(new Cause.IllegalArgumentError(`config path: ${config} requires quoting for ProxyJump`))),
                ProxyCommand: ({ command }) =>
                    pipe(
                        CommandLine.join(command, { format: 'posix' }),
                        Result.mapError(() => new Cause.IllegalArgumentError('proxy command contains invalid characters')),
                        Result.map((line) => ({ ProxyCommand: line.toLowerCase() === 'none' ? `'${line}'` : line.replaceAll('%', '%%') })),
                    ),
            });
            const knownHostLines = endpoints.flatMap(({ name, trust }) => Destination.fields.trust.matchOrElse(trust, { HostKeys: ({ keys }) => keys.map((key) => `${name} ${key}\n`), Authority: ({ keys }) => keys.map((key) => `@cert-authority ${name} ${key}\n`) }, () => [])).join('');
            const entries = Array.map(endpoints, (entry) => {
                const at = (main: string, hop: string) => path.join(entry === this ? home : path.join(home, 'hops'), entry === this ? main : hop);
                const auth = Destination.fields.identity.match(entry.identity, {
                    Key: ({ file, certificate }) => ({ directives: { IdentityFile: file, ...Record.getSomes({ CertificateFile: certificate }), IdentitiesOnly: 'yes', IdentityAgent: 'none' }, files: Record.empty<string, string>() }),
                    PrivateKey: ({ key, certificate }) => {
                        const keyFile = at('identity', `${entry.name}.key`);
                        const certFile = at('identity-cert.pub', `${entry.name}-cert.pub`);
                        return {
                            directives: { IdentityFile: keyFile, ...Record.getSomes({ CertificateFile: Option.as(certificate, certFile) }), IdentitiesOnly: 'yes', IdentityAgent: 'none' },
                            files: { [keyFile]: key.pipe(Redacted.value, withNewline), ...Record.getSomes({ [certFile]: Option.map(certificate, withNewline) }) },
                        };
                    },
                    Agent: ({ socket, key, forwarded }) => {
                        const agent = at('agent.pub', `${entry.name}.pub`);
                        return {
                            directives: { IdentityFile: Option.match(key, { onNone: () => 'none', onSome: () => agent }), ...Record.getSomes({ IdentityAgent: socket, IdentitiesOnly: Option.as(key, 'yes') }), ...(forwarded && { ForwardAgent: [Option.getOrElse(socket, () => 'yes')] }) },
                            files: Record.getSomes({ [agent]: Option.map(key, withNewline) }),
                        };
                    },
                    None: () => ({ directives: { IdentityFile: 'none', IdentityAgent: 'none' }, files: Record.empty<string, string>() }),
                });
                return {
                    block: {
                        Host: entry.name,
                        HostName: Host.formatHost(entry.host),
                        User: entry.user,
                        ...Record.getSomes({ Port: Option.map(entry.port, globalThis.String) }),
                        ...auth.directives,
                        ...Destination.fields.trust.matchOrElse(
                            entry.trust,
                            {
                                KnownHosts: ({ files }) => ({ UserKnownHostsFile: [...files], StrictHostKeyChecking: 'yes' }),
                                AcceptNew: ({ knownHosts }) => Option.match(knownHosts, { onNone: () => ({ HostKeyAlias: entry.name, UserKnownHostsFile: [path.join(home, 'tofu_hosts')], StrictHostKeyChecking: 'accept-new' }), onSome: (file) => ({ UserKnownHostsFile: [file], StrictHostKeyChecking: 'accept-new' }) }),
                            },
                            () => ({ HostKeyAlias: entry.name }),
                        ),
                    },
                    files: auth.files,
                };
            });
            const blocks = Array.map(entries, Struct.get('block'));
            const text = [
                { ...Array.headNonEmpty(blocks), ...routeFields, ControlMaster: 'auto', ControlPath: [control], ControlPersist: `${Duration.toSeconds(this.persist)}` },
                ...Array.tailNonEmpty(blocks),
                {
                    Host: '*',
                    UserKnownHostsFile: String.isNonEmpty(knownHostLines) ? [known] : 'none',
                    GlobalKnownHostsFile: 'none',
                    StrictHostKeyChecking: 'yes',
                    UpdateHostKeys: 'no',
                    BatchMode: 'yes',
                    ExitOnForwardFailure: 'yes',
                    StreamLocalBindUnlink: 'yes',
                    ...(this.compression && { Compression: 'yes' }),
                    ...Record.getSomes({ ConnectTimeout: Option.map(this.timeout, (timeout) => `${Duration.toSeconds(timeout)}`), ServerAliveInterval: Option.map(this.keepalive, ({ interval }) => `${Duration.toSeconds(interval)}`), ServerAliveCountMax: Option.map(this.keepalive, ({ count }) => `${count}`) }),
                },
            ]
                .reduce((document, block) => document.append(block), new SSHConfig())
                .toString();
            return Record.fromEntries([...(String.isNonEmpty(knownHostLines) ? [[known, knownHostLines] as const] : []), [config, text] as const, ...entries.flatMap(({ files }) => Record.toEntries(files))]);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPositivePort = Schema.is(PositivePort);
const isSeconds = Schema.is(Seconds);
const withNewline = (text: string) => (text.endsWith('\n') ? text : `${text}\n`);
const resolveHome = (alias: string, home?: string) => (home === undefined ? Effect.try({ try: homedir, catch: SshError.from({ _tag: 'Protocol', detail: 'unable to resolve home directory' }, alias) }) : Effect.succeed(home));

const withoutCanonicalize = (config: SSHConfig): SSHConfig =>
    new SSHConfig(...Array.filterMap(config, (line) => (line.type === LineType.DIRECTIVE && line.param.toLowerCase() === 'canonicalizehostname' ? Result.failVoid : Result.succeed(line.type === LineType.DIRECTIVE && 'config' in line ? { ...line, config: withoutCanonicalize(line.config) } : line))));

const positiveInt = (value: string | undefined) =>
    Option.fromUndefinedOr(value).pipe(
        Option.filter((text) => /^[1-9]\d*$/v.test(text)),
        Option.map(Number),
    );

const expandTokens = (value: string, tokens: { readonly d: string } & Record.ReadonlyRecord<string, string>) => value.replace(/^~(?=\/|$)/v, () => tokens.d).replaceAll(/%(?<key>[%dhnpru])/gv, (token, key: string) => tokens[key] ?? token);

const resolveEndpoint = Effect.fnUntraced(function* (lookup: Lookup, query: { readonly alias: string; readonly user?: string | undefined; readonly port?: number | undefined; readonly trust?: ConfigOptions['trust'] }) {
    const computed = yield* Effect.try({
        try: () => Record.map(lookup.config.compute(query.user === undefined ? { Host: query.alias } : { Host: query.alias, User: query.user }, { ignoreCase: true, matchExec: false }), Array.ensure),
        catch: SshError.from({ _tag: 'Protocol', detail: 'ssh config evaluation failed' }, query.alias),
    });
    const directive = (keyword: string) => (computed[keyword] ?? []).filter((value) => value.toLowerCase() !== 'none');
    const user = query.user ?? computed['user']?.[0] ?? lookup.localUser;
    const port = query.port ?? positiveInt(computed['port']?.[0]).pipe(Option.filter(isPositivePort), Option.getOrUndefined);
    const tokens = (host: string) => ({ '%': '%', d: lookup.home, u: lookup.localUser, r: user, h: host, n: query.alias, p: `${port ?? 22}` });
    const host = expandTokens(computed['hostname']?.[0] ?? query.alias, tokens(query.alias));
    const expand = (value: string) => expandTokens(value, tokens(host));
    const agent = computed['identityagent']?.[0];
    const forwarding = computed['forwardagent']?.[0];
    const knownFiles = directive('userknownhostsfile').values().filter(String.isNonEmpty).map(expand).toArray();
    const slug = query.alias
        .toLowerCase()
        .replaceAll(/[^\-0-9a-z]+/gv, '-')
        .replaceAll(/^-+|(?<!-)-+$/gv, '');
    return {
        directive,
        expand,
        seconds: (keyword: string) =>
            pipe(
                Option.fromUndefinedOr(computed[keyword]?.[0]?.trim()),
                Option.filter((text) => /^(?:\d+[dhmsw])*\d+[dhmsw]?$/iv.test(text)),
                Option.map((text) => text.matchAll(/(?<amount>\d+)(?<unit>[dhmsw])?/giv).reduce((total, [, amount, unit = 's']) => Duration.sum(total, (durationUnits[unit.toLowerCase()] ?? Duration.seconds)(Number(amount))), Duration.zero)),
                Option.filter(isSeconds),
                Option.map(Duration.toMillis),
                Option.getOrUndefined,
            ),
        endpoint: {
            name: Result.isSuccess(Host.domainNameFromString(query.alias)) ? query.alias : `host-${String.isNonEmpty(slug) ? slug : 'target'}`,
            host,
            ...(port !== undefined && { port }),
            user,
            identity: Match.value({ key: directive('identityfile').find((file) => !file.endsWith('.pub')), agent: agent?.toLowerCase() }).pipe(
                Match.withReturnType<typeof endpoint.identity.Encoded>(),
                Match.whenOr({ key: Match.string, agent: Match.undefined }, { key: Match.string, agent: 'none' }, ({ key }) => ({ _tag: 'Key', file: expand(key), ...Record.getSomes({ certificate: Option.map(Array.head(directive('certificatefile')), expand) }) })),
                Match.when({ agent: 'none' }, () => ({ _tag: 'None' })),
                Match.orElse(() => ({
                    _tag: 'Agent',
                    ...Record.getSomes({ socket: Option.map(Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(agent), (value) => value !== 'SSH_AUTH_SOCK'), Option.filter(Option.fromUndefinedOr(forwarding), (value) => !['yes', 'no', 'ssh_auth_sock'].includes(value.toLowerCase()))]), expand) }),
                    forwarded: forwarding !== undefined && forwarding.toLowerCase() !== 'no',
                })),
            ),
            trust:
                query.trust ??
                (computed['stricthostkeychecking']?.[0]?.toLowerCase() === 'accept-new' ? { _tag: 'AcceptNew', ...Record.getSomes({ knownHosts: Array.head(knownFiles) }) } : { _tag: 'KnownHosts', files: Array.isReadonlyArrayNonEmpty(knownFiles) ? knownFiles : [posix.join(lookup.home, '.ssh', 'known_hosts')] }),
        } satisfies typeof Destination.Encoded,
    };
});

const resolveHops = (lookup: Lookup, jumps: string, seen: HashSet.HashSet<string>): Effect.Effect<{ readonly hops: readonly (typeof Destination.Encoded)[]; readonly seen: HashSet.HashSet<string> }, SshError> =>
    Effect.reduce(
        jumps.split(','),
        () => ({ hops: Array.empty<typeof Destination.Encoded>(), seen }),
        Effect.fnUntraced(function* (state, spec: string, index: number) {
            const invalid = SshError.from({ _tag: 'Protocol', detail: `invalid ProxyJump ${spec}` }, spec);
            const groups = yield* Effect.fromOption(Option.fromNullishOr(jumpPattern.exec(spec.trim().replace(/^ssh:\/\//iv, ''))?.groups), invalid);
            const alias = yield* Effect.fromOption(Option.fromUndefinedOr(groups['bracketed'] ?? groups['host'] ?? groups['ipv6']), invalid);
            const port = yield* Result.transposeMapOption(Option.fromUndefinedOr(groups['bracketPort'] ?? groups['port']), (raw) => positiveInt(raw).pipe(Option.filter(isPositivePort), Result.fromOption(SshError.from({ _tag: 'Protocol', detail: `invalid port in ProxyJump ${spec}` }, spec)))).pipe(Effect.fromResult);
            const visited = yield* state.seen.pipe(HashSet.add(alias.toLowerCase()), Result.liftPredicate(Predicate.not(Equal.equals(state.seen)), SshError.from({ _tag: 'Protocol', detail: `ProxyJump cycle at ${alias}` }, alias)), Effect.fromResult);
            const hop = yield* resolveEndpoint(lookup, { alias, user: groups['user'], port: Option.getOrUndefined(port) });
            const nested = yield* (index === 0 ? Array.head(hop.directive('proxyjump')) : Option.none()).pipe(Option.match({ onNone: () => Effect.succeed({ hops: [], seen: visited }), onSome: (inner) => resolveHops(lookup, inner, visited) }));
            return { hops: [...state.hops, ...nested.hops, hop.endpoint], seen: nested.seen };
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
