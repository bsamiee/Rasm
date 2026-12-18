import { layer } from '@effect/platform-node/NodeServices';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { Array, Cause, Deferred, Duration, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, Stream, Struct } from 'effect';
import { Host } from 'effect/net';
import { ChildProcess } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl';
const baseHost = { name: 'somehost', host: '192.0.2.7', port: 2222, user: 'remuser', identity: { _tag: 'Agent', socket: '/run/agent.sock' }, trust: { _tag: 'HostKeys', keys: [key] }, route: { _tag: 'Direct', preferred: [] }, persist: 90_000 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Expanded = Schema.Literals(['%', '$', '"', "'", '\\', '\n', '\r', '\0']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveConfig = Effect.fnUntraced(function* (words: readonly string[]) {
    const handle = yield* ChildProcess.make('ssh', ['-G', ...words], { stdin: 'ignore' });
    const [lines, code] = yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runCollect), handle.exitCode], { concurrency: 'unbounded' });
    return code === 0
        ? Record.map(
              Array.groupBy(lines, (line) => line.slice(0, line.indexOf(' '))),
              Array.map((line) => line.slice(line.indexOf(' ') + 1)),
          )
        : yield* new Cause.UnknownError(code, `ssh -G ${words.join(' ')} exited ${code}`);
}, Effect.scoped);
const setupHost = Effect.fnUntraced(function* (fields: Readonly<Record<string, unknown>>) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    const [ssh, host] = yield* Effect.all([SshClient.make(folder), Schema.decodeEffect(Destination)({ ...baseHost, ...fields })]);
    yield* ssh.configure(host);
    return { folder, host, config: host.configPath(path, folder) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('Destination', (methods) => {
    methods.effect(
        'writes a config the OpenSSH client resolves to the dial, user, key, certificate, shared connection, and timings of its host',
        Effect.fnUntraced(function* () {
            const { folder, host, config } = yield* setupHost({ identity: { _tag: 'Key', file: '/keys/id', certificate: '/keys/id-cert.pub' }, timeout: 7000, keepalive: { interval: 4000, count: 5 } });
            const [shared, own] = yield* Effect.all([resolveConfig(['-F', config, host.name]), resolveConfig(['-F', config, '-S', 'none', host.name])]);
            assert.deepStrictEqual(Struct.pick(shared, ['hostname', 'port', 'user', 'hostkeyalias', 'identityfile', 'certificatefile', 'controlmaster', 'controlpath', 'controlpersist', 'connecttimeout', 'serveraliveinterval', 'serveralivecountmax', 'stricthostkeychecking', 'batchmode']), {
                hostname: ['192.0.2.7'],
                port: ['2222'],
                user: ['remuser'],
                hostkeyalias: ['somehost'],
                identityfile: ['/keys/id'],
                certificatefile: ['/keys/id-cert.pub'],
                controlmaster: ['auto'],
                controlpath: [`${folder}/somehost/control`],
                controlpersist: ['90'],
                connecttimeout: ['7'],
                serveraliveinterval: ['4'],
                serveralivecountmax: ['5'],
                stricthostkeychecking: ['true'],
                batchmode: ['yes'],
            });
            assert.deepStrictEqual([Struct.pick(own, ['hostname', 'port', 'user', 'hostkeyalias', 'identityfile']), Record.has(own, 'controlpath')], [{ hostname: ['192.0.2.7'], port: ['2222'], user: ['remuser'], hostkeyalias: ['somehost'], identityfile: ['/keys/id'] }, false]);
        }),
    );

    methods.effect(
        'writes the agent socket of an agent identity, and leaves the timings a host omits at the OpenSSH defaults',
        Effect.fnUntraced(function* () {
            const { host, config } = yield* setupHost({});
            assert.deepStrictEqual(Struct.pick(yield* resolveConfig(['-F', config, host.name]), ['identityagent', 'connecttimeout', 'serveraliveinterval', 'serveralivecountmax']), { identityagent: ['/run/agent.sock'], connecttimeout: ['none'], serveraliveinterval: ['0'], serveralivecountmax: ['3'] });
        }),
    );

    methods.effect(
        'routes a host through its hops in order, each hop resolving to its own dial and user',
        Effect.fnUntraced(function* () {
            const hops = [
                { name: 'first.hop', host: '198.51.100.4', port: 2201, user: 'hopper', identity: { _tag: 'Key', file: '/keys/first' }, trust: { _tag: 'HostKeys', keys: [key] } },
                { name: 'second.hop', host: '203.0.113.9', user: 'skipper', identity: { _tag: 'Agent', socket: '/run/second.sock' }, trust: { _tag: 'HostKeys', keys: [key] } },
            ];
            const { host, config } = yield* setupHost({ route: { _tag: 'Jump', hops } });
            const [routed, first, second] = yield* Effect.all([resolveConfig(['-F', config, host.name]), resolveConfig(['-F', config, 'first.hop']), resolveConfig(['-F', config, 'second.hop'])]);
            assert.deepStrictEqual(
                [Struct.pick(routed, ['proxyjump']), Struct.pick(first, ['hostname', 'port', 'user', 'identityfile']), Struct.pick(second, ['hostname', 'port', 'user', 'identityagent'])],
                [{ proxyjump: ['first.hop,second.hop'] }, { hostname: ['198.51.100.4'], port: ['2201'], user: ['hopper'], identityfile: ['/keys/first'] }, { hostname: ['203.0.113.9'], port: ['22'], user: ['skipper'], identityagent: ['/run/second.sock'] }],
            );
        }),
    );

    methods.effect(
        'writes its files and the public key its agent identity offers, readable only by their owner',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const { folder, config } = yield* setupHost({ identity: { _tag: 'Agent', socket: '/run/agent.sock', key } });
            const [stats, texts, read] = yield* Effect.all([
                Effect.forEach(['somehost', 'somehost/config', 'somehost/known_hosts', 'somehost/agent.pub'], (file) => fs.stat(path.join(folder, file))),
                Effect.forEach(['somehost/agent.pub', 'somehost/known_hosts'], (file) => fs.readFileString(path.join(folder, file))),
                resolveConfig(['-F', config, 'somehost']),
            ]);
            assert.deepStrictEqual([stats.map(({ mode }) => (mode & 0o777).toString(8)), texts, Struct.pick(read, ['identityfile', 'identitiesonly'])], [['700', '600', '600', '600'], [`${key}\n`, `somehost ${key}\n`], { identityfile: [path.join(folder, 'somehost', 'agent.pub')], identitiesonly: ['yes'] }]);
        }),
    );

    methods.effect.prop(
        'refuses a user name, an identity file, an agent socket, and a folder holding a character the OpenSSH client or its shell expands',
        { before: Schema.String, expanded: Expanded, after: Schema.String },
        Effect.fnUntraced(function* ({ before, expanded, after }) {
            const text = `${before}${expanded}${after}`;
            const refused = yield* Effect.all({
                user: Effect.isFailure(Schema.decodeEffect(Destination)({ ...baseHost, user: text })),
                file: Effect.isFailure(Schema.decodeEffect(Destination)({ ...baseHost, identity: { _tag: 'Key', file: text } })),
                socket: Effect.isFailure(Schema.decodeEffect(Destination)({ ...baseHost, identity: { _tag: 'Agent', socket: text } })),
                folder: Effect.isFailure(SshClient.make(text)),
            });
            assert.deepStrictEqual(refused, { user: true, file: true, socket: true, folder: true });
        }),
        { arbitrary: { runs: 15, concurrency: 8 } },
    );

    methods.effect(
        'resolves a config alias with token expansion, durations, and its jump host',
        Effect.fnUntraced(function* () {
            const text = [
                'Host bastion',
                '  HostName 10.0.0.10',
                '  User ops',
                '  Port 2222',
                '  IdentityFile ~/.ssh/id_bastion',
                '  StrictHostKeyChecking accept-new',
                'Host app',
                '  HostName %n.internal',
                '  User deploy',
                '  ProxyJump bastion',
                '  ControlPersist 2m30s',
                '  ConnectTimeout 15s',
                '  ServerAliveInterval 30s',
                '  ServerAliveCountMax 4',
                '  Compression yes',
                '  IdentityFile ~/.ssh/%r_%p',
                '  UserKnownHostsFile ~/.ssh/known_%n',
                '  CanonicalizeHostname yes',
            ].join('\n');
            const parsed = yield* Destination.fromConfigText('app', { text, home: '/home/tester', defaultUser: 'tester' });
            assert.deepStrictEqual<unknown>(
                {
                    name: parsed.name,
                    host: Host.formatHost(parsed.host),
                    user: parsed.user,
                    persist: Duration.toSeconds(parsed.persist),
                    timeout: Option.map(parsed.timeout, Duration.toSeconds),
                    keepalive: Option.map(parsed.keepalive, ({ interval, count }) => ({ interval: Duration.toSeconds(interval), count })),
                    compression: parsed.compression,
                    identity: parsed.identity,
                    trust: parsed.trust,
                },
                {
                    name: 'app',
                    host: 'app.internal',
                    user: 'deploy',
                    persist: 150,
                    timeout: Option.some(15),
                    keepalive: Option.some({ interval: 30, count: 4 }),
                    compression: true,
                    identity: { _tag: 'Key', file: '/home/tester/.ssh/deploy_22', certificate: Option.none() },
                    trust: { _tag: 'KnownHosts', files: ['/home/tester/.ssh/known_app'] },
                },
            );
            assertTrue(parsed.route._tag === 'Jump');
            assert.deepStrictEqual<unknown>(
                parsed.route.hops.map(({ name, host, port, user, identity, trust }) => ({ name, host: Host.formatHost(host), port, user, identity, trust })),
                [{ name: 'bastion', host: '10.0.0.10', port: Option.some(2222), user: 'ops', identity: { _tag: 'Key', file: '/home/tester/.ssh/id_bastion', certificate: Option.none() }, trust: { _tag: 'AcceptNew', knownHosts: Option.none() } }],
            );
        }),
    );

    methods.effect(
        'does not apply Match exec directives when resolving a config alias',
        Effect.fnUntraced(function* () {
            const text = ['Match exec "true"', '  HostName ignored.invalid', '  User ignored', 'Host app', '  HostName app.internal', '  User deploy'].join('\n');
            const parsed = yield* Destination.fromConfigText('app', { text, home: '/home/tester', defaultUser: 'tester' });
            assert.deepStrictEqual([Host.formatHost(parsed.host), parsed.user], ['app.internal', 'deploy']);
        }),
    );

    methods.effect(
        'resolves a ProxyCommand from a config file with the specified destination tokens',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const config = path.join(yield* fs.makeTempDirectoryScoped(), 'ssh_config');
            yield* fs.writeFileString(config, ['Host proxied', '  HostName 10.0.0.5', '  User admin', '  ProxyCommand nc %h %p'].join('\n'));
            const host = yield* Destination.fromConfig('proxied', { path: config, home: '/home/tester', defaultUser: 'tester' });
            assert.deepStrictEqual(host.route, { _tag: 'ProxyCommand', command: ['nc', '10.0.0.5', '22'] });
        }),
    );

    methods.effect(
        'refuses a cycle in ProxyJump resolution',
        Effect.fnUntraced(function* () {
            const text = ['Host looped-a', '  ProxyJump looped-b', 'Host looped-b', '  ProxyJump looped-a'].join('\n');
            const error = yield* Effect.flip(Destination.fromConfigText('looped-a', { text, home: '/home/tester', defaultUser: 'tester' }));
            assertTrue(error._tag === 'SshError');
            assert.deepStrictEqual(error.reason, { _tag: 'Protocol', detail: 'ProxyJump cycle at looped-a' });
        }),
    );

    methods.for(['#remuser', '=remuser', '~remuser', 'rem\uD800user'])('refuses %j, which the OpenSSH client reads as a comment, a separator, or a home folder, or no UTF-8 file can hold', (text) => {
        assert.deepStrictEqual([Schema.decodeResult(Destination)({ ...baseHost, user: text }), Schema.decodeResult(Destination)({ ...baseHost, identity: { _tag: 'Agent', socket: text } })].map(Result.isFailure), [true, true]);
    });

    methods.effect.each([' padded ', '\tindented', 'rem user #1'])(
        'writes %j so the OpenSSH client reads it back unchanged as a user name and an agent socket',
        Effect.fnUntraced(function* (text) {
            const { host, config } = yield* setupHost({ user: text, identity: { _tag: 'Agent', socket: text } });
            assert.deepStrictEqual(Struct.pick(yield* resolveConfig(['-F', config, host.name]), ['user', 'identityagent']), { user: [text], identityagent: [text] });
        }),
    );

    methods.effect.prop(
        'writes every user name, identity file, certificate file, and folder name it accepts so the OpenSSH client reads it back unchanged',
        { user: Destination.fields.user, file: Destination.fields.user, certificate: Destination.fields.user, inside: Destination.fields.user.check(Schema.isMaxLength(8)) },
        Effect.fnUntraced(function* ({ user, file, certificate, inside }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = path.join(yield* fs.makeTempDirectoryScoped({ directory: '/tmp' }), inside);
            const [ssh, host] = yield* Effect.all([SshClient.make(folder), Schema.decodeEffect(Destination)({ ...baseHost, user, identity: { _tag: 'Key', file, certificate } })]);
            yield* ssh.configure(host);
            assert.deepStrictEqual(Struct.pick(yield* resolveConfig(['-F', host.configPath(path, folder), 'somehost']), ['user', 'identityfile', 'certificatefile', 'controlpath', 'userknownhostsfile']), {
                user: [user],
                identityfile: [file],
                certificatefile: [certificate],
                controlpath: [host.controlPath(path, folder)],
                userknownhostsfile: [path.join(folder, 'somehost', 'known_hosts')],
            });
        }),
        { arbitrary: { runs: 15, concurrency: 8 } },
    );

    methods.effect(
        'configures a folder exactly when OpenSSH reaches a socket at its control path with the suffix a master appends, on both sides of the socket path limit',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const base = yield* fs.makeTempDirectoryScoped({ directory: '/tmp' });
            const host = yield* Schema.decodeEffect(Destination)(baseHost);
            const outcomes = yield* Effect.forEach(Array.range(80, 112), (length) =>
                Effect.gen(function* () {
                    const folder = path.join(base, 'f'.repeat(length - base.length - path.join('', host.name, 'control').length - 2));
                    const control = host.controlPath(path, folder);
                    const listening = `${control}.${'x'.repeat(16)}`;
                    const reached = yield* Deferred.make<void>();
                    yield* fs.makeDirectory(path.dirname(control), { recursive: true });
                    yield* make({ path: listening }).pipe(
                        Effect.flatMap((server) => Effect.forkScoped(server.run(() => Deferred.succeed(reached, undefined)))),
                        Effect.ignore,
                    );
                    yield* Effect.flatMap(ChildProcess.make('ssh', ['-F', 'none', '-o', 'ProxyCommand=false', '-S', listening, '-O', 'check', host.name], { stdin: 'ignore' }), Struct.get('exitCode'));
                    const configured = yield* Effect.flatMap(SshClient.make(folder), (ssh) => ssh.configure(host)).pipe(Effect.isSuccess);
                    return { length: new TextEncoder().encode(control).length, reached: yield* Deferred.isDone(reached), configured };
                }).pipe(Effect.scoped),
            );
            assert.deepStrictEqual([Array.sort(Array.dedupe(outcomes.map(Struct.get('reached'))), Order.Boolean), outcomes.filter(({ reached, configured }) => reached !== configured)], [[false, true], []]);
        }),
    );

    methods.for([
        { millis: -1000, accepted: false },
        { millis: 0, accepted: false },
        { millis: 999, accepted: false },
        { millis: 1000, accepted: true },
        { millis: 1001, accepted: false },
        { millis: 2_147_483_647_000, accepted: true },
        { millis: 2_147_483_648_000, accepted: false },
    ])('decides $millis ms in every timing field by the whole seconds from 1 to 2^31 - 1 that OpenSSH reads', ({ millis, accepted }) => {
        const fields = { persist: { persist: millis }, timeout: { timeout: millis }, interval: { keepalive: { interval: millis, count: 1 } }, preferred: { route: { _tag: 'Direct', preferred: [{ host: '192.0.2.8', timeout: millis }] } } } as const;
        assert.deepStrictEqual(
            Record.map(fields, (field) => Result.isSuccess(Schema.decodeResult(Destination)({ ...baseHost, ...field }))),
            Record.map(fields, () => accepted),
        );
    });
});
