import { Buffer } from 'node:buffer';
import process from 'node:process';
import { Array, Cause, Duration, Effect, flow, Function, Option, type Path, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Base64 } from 'effect/encoding';
import { Host as Address } from 'effect/net';
import { CommandLine } from 'effect/process';
import { SSHConfig } from 'ssh-config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sunPath: Partial<Record.ReadonlyRecord<NodeJS.Platform, number>> = { darwin: 104, linux: 108 };
const decoder = new TextDecoder();

// --- [MODELS] --------------------------------------------------------------------------

const ConfigToken = Schema.NonEmptyString.check(Schema.isPattern(/^(?![#=~])[^\0\n\r"'\\%$\p{Cs}]+$/u));
const PublicKey = Schema.String.check(
    Schema.isPattern(/^[\w.@-]+ [\d+/A-Za-z]+={0,2}$/u),
    Schema.makeFilter(
        (line) => {
            const words = line.split(' ');
            return (
                Predicate.isTupleOf(words, 2) &&
                Result.match(Base64.decode(words[1]), {
                    onFailure: Function.constFalse,
                    onSuccess: (bytes) => {
                        if (bytes.length < 4) {
                            return false;
                        }
                        const size = new DataView(bytes.buffer, bytes.byteOffset, 4).getUint32(0);
                        return 4 + size < bytes.length && decoder.decode(bytes.subarray(4, 4 + size)) === words[0];
                    },
                })
            );
        },
        { expected: 'OpenSSH public key' },
    ),
);
const Seconds = Schema.DurationFromMillis.check(Schema.makeFilter(flow(Duration.toSeconds, Number.isInteger), { expected: 'whole seconds' }), Schema.makeIsGreaterThan({ order: Duration.Order })(Duration.zero));
const address = {
    host: Schema.Union([Schema.IpAddressFromString, Schema.DomainNameFromString]),
    port: Schema.OptionFromOptionalKey(Schema.Port.check(Schema.isGreaterThan(0))),
};
const endpoint = {
    name: Schema.DomainNameFromString,
    user: ConfigToken,
    identity: Schema.TaggedUnion({
        Key: { file: ConfigToken, certificate: Schema.OptionFromOptionalKey(ConfigToken) },
        Agent: { socket: ConfigToken, key: Schema.OptionFromOptionalKey(PublicKey), forwarded: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) },
        None: {},
    }),
    trust: Schema.TaggedUnion({ HostKeys: { keys: Schema.NonEmptyArray(PublicKey) }, Authority: { keys: Schema.NonEmptyArray(PublicKey) } }),
    ...address,
};
class Host extends Schema.Class<Host, { readonly brand: unique symbol }>('Host')({
    ...endpoint,
    route: Schema.TaggedUnion({
        Direct: { preferred: Schema.Array(Schema.Struct({ ...address, timeout: Seconds })) },
        Jump: { hops: Schema.NonEmptyArray(Schema.Struct(endpoint)) },
    }),
    persist: Seconds,
    keepalive: Schema.OptionFromOptionalKey(Schema.Struct({ interval: Seconds, count: Schema.Int.check(Schema.isGreaterThan(0)) })),
    timeout: Schema.OptionFromOptionalKey(Seconds),
    shell: Schema.Literals(['posix', 'powershell']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('posix'))),
}) {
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
        const limit = sunPath[process.platform];
        const hops = Host.fields.route.match(this.route, { Direct: () => [], Jump: ({ hops: routeHops }) => routeHops });
        return Result.gen(this, function* () {
            if (limit === undefined) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`platform: ${process.platform} unsupported, expected ${Struct.keys(sunPath).join(', ')}`));
            }
            const bytes = Buffer.byteLength(control);
            const maxBytes = limit - 18;
            if (bytes > maxBytes) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`control path: ${bytes} bytes exceeds ${maxBytes}-byte limit`));
            }
            if (Array.isReadonlyArrayNonEmpty(hops) && Result.getOrUndefined(CommandLine.quote(config)) !== config) {
                return yield* Result.fail(new Cause.IllegalArgumentError(`config path: ${config} requires quoting for ProxyJump`));
            }
            const known = path.join(folder, this.name, 'known_hosts');
            const endpoints = Array.map(Array.prepend(hops, this), (entry) => ({ entry, agent: path.join(folder, entry.name, 'agent.pub') }));
            const blocks = Array.map(endpoints, ({ entry: { name, user, identity, host, port }, agent }) => ({
                Host: name,
                HostName: Address.formatHost(host),
                User: user,
                HostKeyAlias: name,
                ...Record.getSomes({ Port: Option.map(port, String) }),
                ...Host.fields.identity.match(identity, {
                    Key: ({ file, certificate }) => ({ IdentityFile: file, ...Record.getSomes({ CertificateFile: certificate }), IdentitiesOnly: 'yes', IdentityAgent: 'none' }),
                    Agent: ({ socket, key, forwarded }) => ({ IdentityFile: Option.isSome(key) ? agent : 'none', IdentityAgent: socket, ...Record.getSomes({ IdentitiesOnly: Option.as(key, 'yes'), ForwardAgent: forwarded ? Option.some(socket) : Option.none() }) }),
                    None: () => ({ IdentityFile: 'none', IdentityAgent: 'none' }),
                }),
            }));
            const jump = Array.isReadonlyArrayNonEmpty(hops) ? { ProxyJump: hops.map(({ name }) => name).join(',') } : {};
            const knownHosts = endpoints
                .map(({ entry: { name, trust } }) => {
                    const prefix = Host.fields.trust.match(trust, { HostKeys: () => name, Authority: () => `@cert-authority ${name}` });
                    return `${prefix} ${trust.keys.join(`\n${prefix} `)}\n`;
                })
                .join('');
            const configText = [
                { ...Array.headNonEmpty(blocks), ...jump, ControlMaster: 'auto', ControlPath: [control], ControlPersist: `${Duration.toSeconds(this.persist)}` },
                ...Array.tailNonEmpty(blocks),
                {
                    Host: '*',
                    UserKnownHostsFile: [known],
                    GlobalKnownHostsFile: 'none',
                    StrictHostKeyChecking: 'yes',
                    UpdateHostKeys: 'no',
                    BatchMode: 'yes',
                    ExitOnForwardFailure: 'yes',
                    StreamLocalBindUnlink: 'yes',
                    ...Record.getSomes({
                        ConnectTimeout: Option.map(this.timeout, (timeout) => `${Duration.toSeconds(timeout)}`),
                        ServerAliveInterval: Option.map(this.keepalive, ({ interval }) => `${Duration.toSeconds(interval)}`),
                        ServerAliveCountMax: Option.map(this.keepalive, ({ count }) => `${count}`),
                    }),
                },
            ]
                .reduce((document, block) => document.append(block), new SSHConfig())
                .toString();
            const agentKeys = Record.map(Record.getSomes(Record.fromIterableWith(endpoints, ({ entry: { identity }, agent }) => [agent, Host.fields.identity.matchOrElse(identity, { Agent: ({ key }) => key }, Option.none)])), (key) => `${key}\n`);
            return { [known]: knownHosts, [config]: configText, ...agentKeys };
        });
    }

    // --- [COMMANDS]

    masterCommands(path: Path.Path, folder: string) {
        const config = this.configPath(path, folder);
        const preferred = Host.fields.route.match(this.route, { Direct: ({ preferred: candidates }) => candidates, Jump: () => [] });
        return Array.append(
            preferred.map(({ host, port, timeout }) => Array.make('ssh', '-F', config, '-o', `HostName=${Address.formatHost(host)}`, ...Option.match(port, { onNone: () => [], onSome: (value) => ['-o', `Port=${value}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(timeout)}`, '--', this.name, 'exit')),
            Array.make('ssh', '-F', config, '--', this.name, 'exit'),
        );
    }

    command(path: Path.Path, folder: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, sendEnv: readonly string[] = []) {
        const flags = Array.isReadonlyArrayNonEmpty(sendEnv) ? ['-S', 'none', ...sendEnv.flatMap((name) => ['-o', `SendEnv=${name}`])] : [];
        return Result.map(CommandLine.join(words, { format: this.shell }), (line) => Array.make('ssh', '-F', this.configPath(path, folder), ...flags, '--', this.name, line));
    }

    copyCommand(path: Path.Path, folder: string, direction: 'upload' | 'download', source: string, target: string) {
        const [from, to] = direction === 'upload' ? [path.resolve(source), `${this.name}:${target}`] : [`${this.name}:${source}`, path.resolve(target)];
        return Array.make('scp', '-F', this.configPath(path, folder), '-r', '--', from, to);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
