import { Buffer } from 'node:buffer';
import { homedir } from 'node:os';
import process from 'node:process';
import { Array, Cause, Config, Duration, Effect, FileSystem, Option, Path, pipe, Record, Result, Schema, String, Struct } from 'effect';
import * as Net from 'effect/net';
import { CommandLine } from 'effect/process';
import { SSHConfig } from 'ssh-config';
import { SshError } from '#/error';
import { HostConfig } from '#/host-config';

// --- [TYPES] ---------------------------------------------------------------------------

interface ConfigOptions {
    readonly home?: string | undefined;
    readonly defaultUser?: string | undefined;
    readonly trust?: Parameters<typeof HostConfig.buildEndpoint>[4];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const sunPath: Partial<Record.ReadonlyRecord<NodeJS.Platform, number>> = { darwin: 104, linux: 108 };

// --- [MODELS] --------------------------------------------------------------------------

class Host extends Schema.Class<Host, { readonly brand: unique symbol }>('Host')({
    ...HostConfig.endpointFields,
    route: HostConfig.Route.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ _tag: 'Direct' as const, preferred: [] }))),
    persist: HostConfig.Seconds.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Duration.minutes(5)))),
    keepalive: Schema.OptionFromOptionalKey(Schema.Struct({ interval: HostConfig.Seconds, count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: HostConfig.maxInt32 })) })),
    timeout: Schema.OptionFromOptionalKey(HostConfig.Seconds),
    compression: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    shell: Schema.Literals(['posix', 'powershell']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('posix'))),
}) {
    // --- [CONSTANTS]

    static readonly configToken = HostConfig.ConfigToken;

    // --- [CONSTRUCTORS]

    static readonly fromConfigText = Effect.fn('Host.fromConfigText')(function* (alias: string, options: ConfigOptions & { readonly text: string }) {
        const home = options.home ?? (yield* Effect.try({ try: homedir, catch: SshError.of({ _tag: 'Protocol', detail: 'unable to resolve home directory' }, alias) }));
        const osUser = options.defaultUser ?? HostConfig.readOsUser();
        const defaultUser = osUser !== undefined && String.isNonEmpty(osUser) ? osUser : yield* Config.NonEmptyString('USER').pipe(Effect.orElseSucceed(() => 'root'));
        const parsed = yield* HostConfig.parseText(options.text, alias);
        const computed = yield* HostConfig.compute(parsed, { Host: alias });
        const { endpoint: base, tokens } = HostConfig.buildEndpoint(alias, computed, home, defaultUser, options.trust);
        const route = yield* HostConfig.resolveRoute(parsed, alias, computed, home, defaultUser, tokens);
        const persist = HostConfig.parseDuration(computed['controlpersist']?.[0]);
        const timeout = HostConfig.parseDuration(computed['connecttimeout']?.[0]);
        const aliveInterval = HostConfig.parseDuration(computed['serveraliveinterval']?.[0]);
        const aliveCount = HostConfig.parsePositiveInt(computed['serveralivecountmax']?.[0]) ?? 3;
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
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const resolveDefault = Effect.gen(function* () {
            const home = options?.home ?? (yield* Effect.try({ try: homedir, catch: SshError.of({ _tag: 'Protocol', detail: 'unable to resolve home directory' }, alias) }));
            return { file: path.join(home, '.ssh', 'config'), home };
        });
        const { file, home } = options?.path === undefined ? yield* resolveDefault : { file: options.path, home: options.home };
        const text = yield* fs.readFileString(file);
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
        const hops = HostConfig.Route.matchOrElse(this.route, { Jump: ({ hops: routeHops }) => routeHops }, () => []);
        const allEndpoints = Array.prepend(hops, this);
        return Result.gen(this, function* () {
            yield* Result.fromOption(Schema.decodeOption(HostConfig.ConfigToken)(folder), () => new Cause.IllegalArgumentError(`folder: ${folder} contains disallowed characters`));
            const limit = yield* Result.fromNullishOr(sunPath[process.platform], () => new Cause.IllegalArgumentError(`platform: ${process.platform} unsupported, expected ${Struct.keys(sunPath).join(', ')}`));
            const maxBytes = limit - 18;
            const controlBytes = Buffer.byteLength(control);
            yield* controlBytes <= maxBytes ? Result.void : Result.fail(new Cause.IllegalArgumentError(`control path: ${controlBytes} bytes exceeds ${maxBytes}-byte limit`));
            const names = allEndpoints.map(({ name }) => name.toLowerCase());
            yield* new Set(names).size === names.length ? Result.void : Result.fail(new Cause.IllegalArgumentError(`endpoints: duplicate host name in ${names.join(', ')}`));
            yield* !Array.isReadonlyArrayNonEmpty(hops) || Result.getOrUndefined(CommandLine.quote(config)) === config ? Result.void : Result.fail(new Cause.IllegalArgumentError(`config path: ${config} requires quoting for ProxyJump`));
            const routeFields = yield* HostConfig.Route.match(this.route, {
                Direct: () => Result.succeed<Record.ReadonlyRecord<string, string>>({}),
                Jump: ({ hops: routeHops }) => Result.succeed<Record.ReadonlyRecord<string, string>>({ ProxyJump: routeHops.map(({ name }) => name).join(',') }),
                ProxyCommand: ({ command }) =>
                    pipe(
                        CommandLine.join(command, { format: 'posix' }),
                        Result.mapError(() => new Cause.IllegalArgumentError('proxy command contains invalid characters')),
                        Result.map((line): Record.ReadonlyRecord<string, string> => ({ ProxyCommand: /^none$/iu.test(line) ? `'${line}'` : line.replaceAll('%', '%%') })),
                    ),
            });
            return renderConfigFiles(this, path, folder, allEndpoints, routeFields);
        });
    }

    // --- [COMMANDS]

    masterCommands(path: Path.Path, folder: string): Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<string>> {
        const config = this.configPath(path, folder);
        const preferred = HostConfig.Route.matchOrElse(this.route, { Direct: ({ preferred: candidates }) => candidates }, () => []);
        return Array.append(
            preferred.map(({ host, port, timeout }) => Array.make('ssh', '-F', config, '-o', `HostName=${Net.Host.formatHost(host)}`, ...Option.match(port, { onNone: () => [], onSome: (value) => ['-o', `Port=${value}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(timeout)}`, '--', this.name, 'exit')),
            Array.make('ssh', '-F', config, '--', this.name, 'exit'),
        );
    }

    command(path: Path.Path, folder: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, sendEnv: readonly string[] = []): Result.Result<Array.NonEmptyReadonlyArray<string>, CommandLine.CommandLineError> {
        const flags = Array.isReadonlyArrayNonEmpty(sendEnv) ? ['-S', 'none', ...sendEnv.flatMap((name) => ['-o', `SendEnv=${name}`])] : [];
        return Result.map(CommandLine.join(words, { format: this.shell }), (line) => Array.make('ssh', '-F', this.configPath(path, folder), ...flags, '--', this.name, line));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderConfigFiles = (self: Host, path: Path.Path, folder: string, allEndpoints: Array.NonEmptyReadonlyArray<Host | Extract<Host['route'], { readonly _tag: 'Jump' }>['hops'][number]>, routeFields: Record.ReadonlyRecord<string, string>): Record.ReadonlyRecord<string, string> => {
    const config = self.configPath(path, folder);
    const control = self.controlPath(path, folder);
    const known = path.join(folder, self.name, 'known_hosts');
    const tofu = path.join(folder, self.name, 'tofu_hosts');
    const endpoints = Array.map(allEndpoints, (entry) => ({
        entry,
        agent: entry === self ? path.join(folder, self.name, 'agent.pub') : path.join(folder, self.name, 'hops', `${entry.name}.pub`),
    }));
    const blocks = Array.map(endpoints, ({ entry: { name, user, identity, trust, host, port }, agent }) => ({
        Host: name,
        HostName: Net.Host.formatHost(host),
        User: user,
        ...Record.getSomes({ Port: Option.map(port, globalThis.String) }),
        ...Host.fields.identity.match(identity, {
            Key: ({ file, certificate }) => ({ IdentityFile: file, ...Record.getSomes({ CertificateFile: certificate }), IdentitiesOnly: 'yes', IdentityAgent: 'none' }),
            Agent: ({ socket, key, forwarded }) => ({
                IdentityFile: Option.match(key, { onNone: () => 'none', onSome: () => agent }),
                ...Record.getSomes({ IdentityAgent: socket, IdentitiesOnly: Option.as(key, 'yes') }),
                ...(forwarded ? { ForwardAgent: [Option.getOrElse(socket, () => 'yes')] } : {}),
            }),
            None: () => ({ IdentityFile: 'none', IdentityAgent: 'none' }),
        }),
        ...HostConfig.Trust.matchOrElse(
            trust,
            {
                KnownHosts: ({ files }) => ({ UserKnownHostsFile: [...files], StrictHostKeyChecking: 'yes' }),
                AcceptNew: ({ knownHosts }) =>
                    Option.match(knownHosts, {
                        onNone: () => ({ HostKeyAlias: name, UserKnownHostsFile: [tofu], StrictHostKeyChecking: 'accept-new' }),
                        onSome: (file) => ({ UserKnownHostsFile: [file], StrictHostKeyChecking: 'accept-new' }),
                    }),
            },
            () => ({ HostKeyAlias: name }),
        ),
    }));
    const knownHosts = endpoints
        .flatMap(({ entry: { name, trust } }) =>
            HostConfig.Trust.matchOrElse(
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
        { ...Array.headNonEmpty(blocks), ...routeFields, ControlMaster: 'auto', ControlPath: [control], ControlPersist: `${Duration.toSeconds(self.persist)}` },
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
            ...(self.compression ? { Compression: 'yes' } : {}),
            ...Record.getSomes({
                ConnectTimeout: Option.map(self.timeout, (timeout) => `${Duration.toSeconds(timeout)}`),
                ServerAliveInterval: Option.map(self.keepalive, ({ interval }) => `${Duration.toSeconds(interval)}`),
                ServerAliveCountMax: Option.map(self.keepalive, ({ count }) => `${count}`),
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
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
