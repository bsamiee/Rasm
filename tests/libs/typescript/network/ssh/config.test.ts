import { Buffer } from 'node:buffer';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { Forward } from '@rasm/ssh/forward';
import { Array, Cause, Duration, Effect, FileSystem, Option, Path, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { Host } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl';
const sunPath: Partial<Record.ReadonlyRecord<NodeJS.Platform, number>> = { darwin: 104, linux: 108 };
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

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('config', (methods) => {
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
            assert.deepStrictEqual(Struct.pick(yield* resolveConfig(['-F', config, host.name]), ['identityagent', 'connecttimeout', 'serveraliveinterval', 'serveralivecountmax']), {
                identityagent: ['/run/agent.sock'],
                connecttimeout: ['none'],
                serveraliveinterval: ['0'],
                serveralivecountmax: ['3'],
            });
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
        { arbitrary: { runs: 15, concurrency: 8, seed: 2026 } },
    );

    methods.effect(
        'parses OpenSSH config text and files with token expansion, convtime, ProxyJump recursion, cycle detection, and disabled Match exec',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const dir = yield* fs.makeTempDirectoryScoped();
            const configText = [
                'Match exec "true"',
                '  HostName hijacked.invalid',
                '  User hijacked',
                '',
                'Host bastion',
                '  HostName 10.0.0.10',
                '  User ops',
                '  Port 2222',
                '  IdentityFile ~/.ssh/id_bastion',
                '  StrictHostKeyChecking accept-new',
                '',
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
                '',
                'Host looped-a',
                '  HostName 10.0.0.1',
                '  ProxyJump looped-b',
                '',
                'Host looped-b',
                '  HostName 10.0.0.2',
                '  ProxyJump looped-a',
                '',
                'Host proxied',
                '  HostName 10.0.0.5',
                '  User admin',
                '  ProxyCommand nc %h %p',
            ].join('\n');
            const parsed = yield* Destination.fromConfigText('app', { text: configText, home: '/home/tester', defaultUser: 'tester' });
            assert.strictEqual(parsed.name, 'app');
            assert.strictEqual(Host.formatHost(parsed.host), 'app.internal');
            assert.strictEqual(parsed.user, 'deploy');
            assert.strictEqual(Duration.toSeconds(parsed.persist), 150);
            assert.strictEqual(Option.map(parsed.timeout, Duration.toSeconds).pipe(Option.getOrUndefined), 15);
            assert.strictEqual(parsed.compression, true);
            assertTrue(parsed.route._tag === 'Jump', 'the app must route through ProxyJump');
            assert.strictEqual(parsed.route.hops.length, 1);
            assert.strictEqual(parsed.route.hops[0].name, 'bastion');
            const configFile = path.join(dir, 'ssh_config');
            yield* fs.writeFileString(configFile, configText);
            const fromFile = yield* Destination.fromConfig('proxied', { path: configFile, home: '/home/tester', defaultUser: 'tester' });
            assertTrue(fromFile.route._tag === 'ProxyCommand', 'the proxied host must route through ProxyCommand');
            assert.deepStrictEqual(fromFile.route.command, ['nc', '10.0.0.5', '22']);
            const cycleError = yield* Effect.flip(Destination.fromConfigText('looped-a', { text: configText, home: '/home/tester', defaultUser: 'tester' }));
            assert.strictEqual(cycleError._tag, 'SshError');
        }),
    );

    methods.for(['#remuser', '=remuser', '~remuser', 'rem\uD800user'])('refuses %j, which the OpenSSH client reads as a comment, a separator, or a home folder, or no UTF-8 file can hold', (text) => {
        assert.deepStrictEqual([Schema.decodeResult(Destination)({ ...baseHost, user: text }), Schema.decodeResult(Destination)({ ...baseHost, identity: { _tag: 'Agent', socket: text } })].map(Result.isFailure), [true, true]);
    });

    methods.effect.each(['two words', ' padded ', '\tindented', 'rem#user', 'rem=user', 'rem~user', 'rem user #1', 'ユーザー'])(
        'writes %j so the OpenSSH client reads it back unchanged as a user name and an agent socket',
        Effect.fnUntraced(function* (text) {
            const { host, config } = yield* setupHost({ user: text, identity: { _tag: 'Agent', socket: text } });
            assert.deepStrictEqual(Struct.pick(yield* resolveConfig(['-F', config, host.name]), ['user', 'identityagent']), { user: [text], identityagent: [text] });
        }),
    );

    methods.effect.prop(
        'writes every user name, identity file, certificate file, and folder it accepts so the OpenSSH client reads it back unchanged, and refuses a folder whose control socket an OpenSSH master cannot bind',
        { user: Destination.fields.user, file: Destination.fields.user, certificate: Destination.fields.user, inside: Destination.fields.user },
        Effect.fnUntraced(function* ({ user, file, certificate, inside }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = path.join(yield* fs.makeTempDirectoryScoped(), 'in', inside);
            const [ssh, host] = yield* Effect.all([SshClient.make(folder), Schema.decodeEffect(Destination)({ ...baseHost, user, identity: { _tag: 'Key', file, certificate } })]);
            const control = host.controlPath(path, folder);
            const configResult = yield* Effect.option(ssh.configure(host));
            const read = yield* configResult.pipe(Option.as(resolveConfig(['-F', host.configPath(path, folder), 'somehost'])), Effect.transposeOption);
            const sunPathLimit = sunPath[process.platform] ?? 0;
            assert.deepStrictEqual(
                Option.map(read, Struct.pick(['user', 'identityfile', 'certificatefile', 'controlpath', 'userknownhostsfile'])),
                Option.liftPredicate({ user: [user], identityfile: [file], certificatefile: [certificate], controlpath: [control], userknownhostsfile: [path.join(folder, 'somehost', 'known_hosts')] }, () => Buffer.byteLength(control) + 17 < sunPathLimit),
            );
        }),
        { arbitrary: { runs: 15, concurrency: 8, seed: 2026 } },
    );

    methods.effect(
        'parses OpenSSH config text and files with token expansion, convtime, ProxyJump recursion, cycle detection, and disabled Match exec',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const dir = yield* fs.makeTempDirectoryScoped();
            const configText = [
                'Match exec "true"',
                '  HostName hijacked.invalid',
                '  User hijacked',
                '',
                'Host bastion',
                '  HostName 10.0.0.10',
                '  User ops',
                '  Port 2222',
                '  IdentityFile ~/.ssh/id_bastion',
                '  StrictHostKeyChecking accept-new',
                '',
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
                '',
                'Host looped-a',
                '  HostName 10.0.0.1',
                '  ProxyJump looped-b',
                '',
                'Host looped-b',
                '  HostName 10.0.0.2',
                '  ProxyJump looped-a',
                '',
                'Host proxied',
                '  HostName 10.0.0.5',
                '  User admin',
                '  ProxyCommand nc %h %p',
            ].join('\n');
            const parsed = yield* Destination.fromConfigText('app', { text: configText, home: '/home/tester', defaultUser: 'tester' });
            assert.strictEqual(parsed.name, 'app');
            assert.strictEqual(Host.formatHost(parsed.host), 'app.internal');
            assert.strictEqual(parsed.user, 'deploy');
            assert.strictEqual(Duration.toSeconds(parsed.persist), 150);
            assert.strictEqual(Option.map(parsed.timeout, Duration.toSeconds).pipe(Option.getOrUndefined), 15);
            assert.strictEqual(parsed.compression, true);
            assertTrue(parsed.route._tag === 'Jump', 'the app must route through ProxyJump');
            assert.strictEqual(parsed.route.hops.length, 1);
            assert.strictEqual(parsed.route.hops[0].name, 'bastion');
            const configFile = path.join(dir, 'ssh_config');
            yield* fs.writeFileString(configFile, configText);
            const fromFile = yield* Destination.fromConfig('proxied', { path: configFile, home: '/home/tester', defaultUser: 'tester' });
            assertTrue(fromFile.route._tag === 'ProxyCommand', 'the proxied host must route through ProxyCommand');
            assert.deepStrictEqual(fromFile.route.command, ['nc', '10.0.0.5', '22']);
            const cycleError = yield* Effect.flip(Destination.fromConfigText('looped-a', { text: configText, home: '/home/tester', defaultUser: 'tester' }));
            assert.strictEqual(cycleError._tag, 'SshError');
        }),
    );

    methods.prop(
        'accepts a duration in every timing field exactly when it is a whole number of seconds above zero, the unit OpenSSH reads',
        { seconds: Schema.Int.check(Schema.isBetween({ minimum: -2, maximum: 9 })), offset: Schema.Union([Schema.Literal(0), Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 999 }))]) },
        ({ seconds, offset }) => {
            const millis = seconds * 1000 + offset;
            const fields = { persist: { persist: millis }, timeout: { timeout: millis }, interval: { keepalive: { interval: millis, count: 1 } }, timeoutPreferred: { route: { _tag: 'Direct', preferred: [{ host: '192.0.2.8', timeout: millis }] } } } as const;
            const accepted = millis > 0 && millis % 1000 === 0;
            assert.deepStrictEqual(
                Record.map(fields, (field) => Result.isSuccess(Schema.decodeResult(Destination)({ ...baseHost, ...field }))),
                Record.map(fields, () => accepted),
                `${millis} ms`,
            );
        },
        { arbitrary: { seed: 2026 } },
    );

    methods.effect.each([
        { flag: '-R', ends: ['127.0.0.1:0', '127.0.0.1:22'], accepted: true },
        { flag: '-L', ends: ['127.0.0.1:0', '127.0.0.1:22'], accepted: false },
        { flag: '-L', ends: ['127.0.0.1:1', '127.0.0.1:22'], accepted: true },
        { flag: '-L', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { flag: '-R', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { flag: '-R', ends: ['/run/bound.sock', '127.0.0.1:0'], accepted: false },
        { flag: '-D', ends: ['127.0.0.1:0'], accepted: false },
        { flag: '-D', ends: ['127.0.0.1:1'], accepted: true },
    ] as const)(
        'decides the forward %j as the OpenSSH client does, which takes port 0 only for a remote bind',
        Effect.fnUntraced(function* ({ flag, ends: [bind, connect], accepted }) {
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const taken = yield* spawner.exitCode(ChildProcess.make('ssh', ['-F', 'none', '-G', flag, [bind, connect].filter(Predicate.isNotUndefined).join(':'), 'somehost'], { stdin: 'ignore' }));
            const decoded = Schema.decodeUnknownResult(Forward)({ _tag: { '-L': 'Local', '-R': 'Remote', '-D': 'Dynamic' }[flag], bind, connect });
            assert.deepStrictEqual([taken === 0, Result.isSuccess(decoded)], [accepted, accepted]);
        }),
    );
});
