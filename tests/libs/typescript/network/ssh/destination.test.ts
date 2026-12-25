import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { SshKey } from '@rasm/ssh/key';
import { fakeControlMaster } from '@rasm/testing/fake-control-master';
import { Array, Effect, Equal, FileSystem, Order, Path, Record, Result, Schema, SchemaIssue, Struct } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

const Expanded = Schema.Literals(['%', '$', '"', "'", '\\', '\n', '\r', '\0']);
const Token = Destination.ConfigToken;

// --- [FIXTURES] ------------------------------------------------------------------------

const key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl';
const base = { name: 'somehost', host: '192.0.2.7', port: 2222, user: 'remuser', identity: { _tag: 'Agent', socket: '/run/agent.sock' }, trust: { _tag: 'HostKeys', keys: [key] }, persist: 90_000 } as const;

const connected = Effect.fnUntraced(function* (fields: Partial<typeof Destination.Encoded>) {
    const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped({ directory: '/tmp' }));
    const ssh = yield* SshClient.make(folder);
    const connection = yield* ssh.connect({ ...base, ...fields });
    return { folder, connection, resolved: yield* connection.configuration };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('Destination', (methods) => {
    methods.effect(
        'writes a configuration the OpenSSH client resolves to the dial, user, key, certificate, shared connection, and timings of its host',
        Effect.fnUntraced(function* () {
            const { connection, resolved } = yield* connected({ identity: { _tag: 'File', paths: ['/keys/id'], certificate: '/keys/id-cert.pub' }, timeout: '7 seconds', keepalive: { interval: 4000, count: 5 } });
            const expected = {
                hostname: ['192.0.2.7'],
                port: ['2222'],
                user: ['remuser'],
                hostkeyalias: [base.name],
                identityfile: ['/keys/id'],
                certificatefile: ['/keys/id-cert.pub'],
                controlmaster: ['auto'],
                controlpath: [connection.controlPath],
                controlpersist: ['90'],
                connecttimeout: ['7'],
                serveraliveinterval: ['4'],
                serveralivecountmax: ['5'],
                stricthostkeychecking: ['true'],
                batchmode: ['yes'],
            };
            assert.deepStrictEqual<unknown>(
                Record.map(expected, (_, name) => resolved[name]),
                expected,
            );
        }),
    );

    methods.effect.each([
        {
            label: 'states every option otherwise',
            text: 'Host prod\n  HostName 192.0.2.9\n  User deploy\n  Port 2200\n  IdentityFile /keys/own\n  IdentitiesOnly yes\n  UserKnownHostsFile /keys/known\n  StrictHostKeyChecking accept-new\n  ConnectTimeout 15s\n  ControlPersist 2m30s\n  ServerAliveInterval 60\n  ServerAliveCountMax 7\n  Compression yes\n  KexAlgorithms curve25519-sha256\n  BatchMode no\n  ControlMaster no\n  ControlPath /run/own\n  ExitOnForwardFailure no\n  RemoteCommand hostname\n  SessionType none\n  StreamLocalBindUnlink no\n',
            needed: { sessiontype: ['default'], remotecommand: undefined },
        },
        { label: 'states nothing', text: '', needed: { controlpersist: ['300'] } },
    ])(
        'reads a file of the user that $label as the OpenSSH client does, but for what one shared connection needs',
        Effect.fnUntraced(function* ({ text, needed }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const config = path.join(yield* fs.makeTempDirectoryScoped(), 'config');
            yield* fs.writeFileString(config, text, { mode: 0o600 });
            const ssh = yield* SshClient.make(yield* fs.makeTempDirectoryScoped({ directory: '/tmp' }));
            const { controlPath, configuration } = yield* ssh.connect({ name: 'prod', config: [config] });
            const { lines } = yield* runProcess(['ssh', '-F', config, '-G', 'prod']);
            const ours = yield* configuration;
            const theirs = Array.groupBy(lines, (line) => line.split(' ', 1).join(''));
            const differing = Array.union(Record.keys(ours), Record.keys(theirs)).filter(
                (name) =>
                    !Equal.equals(
                        ours[name]?.map((value) => `${name} ${value}`),
                        theirs[name],
                    ),
            );
            assert.deepStrictEqual<unknown>(Object.fromEntries(differing.map((name) => [name, ours[name]])), { controlmaster: ['auto'], controlpath: [controlPath], batchmode: ['yes'], exitonforwardfailure: ['yes'], streamlocalbindunlink: ['yes'], ...needed });
        }),
    );

    methods.effect(
        'changes what is stated beside an alias, and leaves the rest to the configuration naming it',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const config = path.join(yield* fs.makeTempDirectoryScoped(), 'config');
            yield* fs.writeFileString(config, 'Host prod\n  HostName 192.0.2.9\n  User deploy\n  ConnectTimeout 15\n  KexAlgorithms curve25519-sha256\n', { mode: 0o600 });
            const ssh = yield* SshClient.make(yield* fs.makeTempDirectoryScoped({ directory: '/tmp' }));
            const { configuration } = yield* ssh.connect('prod', { config: [config], user: 'root', timeout: '7 seconds' });
            assert.deepStrictEqual(Struct.pick(yield* configuration, ['hostname', 'user', 'connecttimeout', 'kexalgorithms']), { hostname: ['192.0.2.9'], user: ['root'], connecttimeout: ['7'], kexalgorithms: ['curve25519-sha256'] });
        }),
    );

    methods.effect.each(['build-box', 'deploy@build-box', 'ssh://build-box', 'ssh://deploy@build-box:2222', 'deploy@192.0.2.7', 'deploy@::1'])(
        'resolves %s to the host, user, and port the OpenSSH client resolves it to',
        Effect.fnUntraced(function* (target) {
            const ssh = yield* SshClient.make(yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped({ directory: '/tmp' })));
            const { stdout } = yield* runProcess(['ssh', '-G', target]);
            const resolved = yield* Effect.flatMap(ssh.connect(target), ({ configuration }) => configuration);
            const directiveLines = Array.filter(stdout.split('\n'), (line) => /^(?:hostname|port|user) /v.test(line));
            assert.deepStrictEqual(
                Array.sort(
                    ['hostname', 'user', 'port'].map((name) => `${name} ${resolved[name]?.[0]}`),
                    Order.String,
                ),
                Array.sort(directiveLines, Order.String),
            );
        }),
    );

    methods.effect(
        'resolves an SSH URI naming an IPv6 address in brackets, which the OpenSSH client refuses',
        Effect.fnUntraced(function* () {
            const ssh = yield* SshClient.make(yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped({ directory: '/tmp' })));
            const { configuration } = yield* ssh.connect('ssh://deploy@[2001:db8::1]:2222');
            assert.deepStrictEqual(Struct.pick(yield* configuration, ['hostname', 'user', 'port']), { hostname: ['2001:db8::1'], user: ['deploy'], port: ['2222'] });
        }),
    );

    methods.effect.each(['', '@build-box', 'deploy@', '-oProxyCommand=id', 'deploy@-oProxyCommand=id', 'a b', 'ssh://build-box:0', 'ssh://build-box/folder'])(
        'refuses %j, which names no host',
        Effect.fnUntraced(function* (target) {
            const ssh = yield* SshClient.make();
            assert.strictEqual((yield* Effect.flip(ssh.connect(target)))._tag, 'SchemaError');
        }),
    );

    methods.effect(
        'routes a host through its hops in order, each hop resolving to its own dial and user',
        Effect.fnUntraced(function* () {
            const hops = [
                { name: 'first.hop', host: '198.51.100.4', port: 2201, user: 'hopper', identity: { _tag: 'File', paths: ['/keys/first'] }, trust: base.trust },
                { name: 'second.hop', host: '203.0.113.9', user: 'skipper', identity: { _tag: 'Agent', socket: '/run/second.sock' }, trust: base.trust },
            ] as const;
            const { connection, resolved } = yield* connected({ route: { _tag: 'Jump', hops } });
            const read = (name: string) => Effect.map(runProcess(['ssh', ...connection.args, '-G', name]), ({ stdout }) => stdout.split('\n'));
            const missing = [Array.difference(['hostname 198.51.100.4', 'port 2201', 'user hopper', 'identityfile /keys/first'], yield* read(hops[0].name)), Array.difference(['hostname 203.0.113.9', 'port 22', 'user skipper', 'identityagent /run/second.sock'], yield* read(hops[1].name))];
            assert.deepStrictEqual([Struct.pick(resolved, ['proxyjump']), missing], [{ proxyjump: ['first.hop,second.hop'] }, [[], []]]);
        }),
    );

    methods.effect(
        'writes its files, a key it holds and the public key its agent offers among them, readable only by their owner',
        Effect.fnUntraced(function* () {
            const [fs, path, { privateKey }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, SshKey.generate()]);
            const hop = { name: 'hop', identity: { _tag: 'PrivateKey', key: privateKey } } as const;
            const { connection, resolved } = yield* connected({ identity: { ...base.identity, key }, route: { _tag: 'Jump', hops: [hop] } });
            const state = path.dirname(connection.controlPath);
            const files = Array.sort(yield* fs.readDirectory(state), Order.String);
            const modes = yield* Effect.forEach(['.', ...files], (file) => Effect.map(fs.stat(path.join(state, file)), ({ mode }) => (mode & 0o777).toString(8)));
            assert.deepStrictEqual(
                [files, modes, yield* fs.readFileString(path.join(state, 'somehost.known')), Struct.pick(resolved, ['identityfile', 'identitiesonly'])],
                [['config', 'hop.key', 'somehost.known', 'somehost.pub'], ['700', '600', '600', '600', '600'], `${base.name} ${key}\n`, { identityfile: [path.join(state, 'somehost.pub')], identitiesonly: ['yes'] }],
            );
        }),
    );

    methods.effect.prop(
        'refuses a user name, an identity file, an agent socket, and a folder holding a character the OpenSSH client or its shell expands',
        { before: Schema.String, expanded: Expanded, after: Schema.String },
        Effect.fnUntraced(function* ({ before, expanded, after }) {
            const text = `${before}${expanded}${after}`;
            const decode = (fields: Readonly<Record<string, unknown>>) => Effect.isFailure(Schema.decodeEffect(Destination)({ ...base, ...fields }));
            const refused = yield* Effect.all({ user: decode({ user: text }), file: decode({ identity: { _tag: 'File', paths: [text] } }), socket: decode({ identity: { _tag: 'Agent', socket: text } }), folder: Effect.isFailure(SshClient.make(text)) });
            assert.deepStrictEqual(refused, { user: true, file: true, socket: true, folder: true });
        }),
        { arbitrary: { runs: 15, concurrency: 8 } },
    );

    methods.for([
        { field: 'user', accepted: ['remuser', 'rem#user', 'rem user'], refused: ['#remuser', '=remuser', '~remuser', 'rem\uD800user'] },
        { field: 'name', accepted: ['up', 'a.b', 'a-b'], refused: ['../up', '-oProxyCommand=id', 'a b', 'a/b', '*'] },
    ] as const)('refuses as $field, naming that field, what OpenSSH reads as a comment, separator, home, option, pattern or folder', ({ field, accepted, refused }) => {
        const refusedAt = (text: string) => Result.match(Schema.decodeResult(Destination)({ ...base, [field]: text }), { onFailure: ({ issue }) => SchemaIssue.makeFormatterStandardSchemaV1()(issue).issues.map(({ path }) => path?.[0]), onSuccess: () => ['accepted'] });
        assert.deepStrictEqual([accepted.map(refusedAt), refused.map(refusedAt)], [accepted.map(() => ['accepted']), refused.map(() => [field])]);
    });

    methods.effect.each([' padded ', '\tindented', 'rem user #1'])(
        'writes %j so the OpenSSH client reads it back unchanged as a user name and an agent socket',
        Effect.fnUntraced(function* (text) {
            const { resolved } = yield* connected({ user: text, identity: { _tag: 'Agent', socket: text } });
            assert.deepStrictEqual(Struct.pick(resolved, ['user', 'identityagent']), { user: [text], identityagent: [text] });
        }),
    );

    methods.effect.prop(
        'writes every user name, distinct identity file in its order, certificate file, and folder name it accepts so the OpenSSH client reads it back unchanged',
        { user: Token, file: Token, other: Token, certificate: Token, inside: Token.check(Schema.isMaxLength(8)) },
        Effect.fnUntraced(function* ({ user, file, other, certificate, inside }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const ssh = yield* SshClient.make(path.join(yield* fs.makeTempDirectoryScoped({ directory: '/tmp' }), inside));
            const connection = yield* ssh.connect({ ...base, user, identity: { _tag: 'File', paths: [file, other], certificate } });
            assert.deepStrictEqual(Struct.pick(yield* connection.configuration, ['user', 'identityfile', 'certificatefile', 'controlpath', 'userknownhostsfile']), {
                user: [user],
                identityfile: Array.dedupe([file, other]),
                certificatefile: [certificate],
                controlpath: [connection.controlPath],
                userknownhostsfile: [path.join(path.dirname(connection.controlPath), 'somehost.known')],
            });
        }),
        { arbitrary: { runs: 15, concurrency: 8 } },
    );

    methods.effect(
        'takes a folder exactly when OpenSSH reaches a master answering at its control path with the suffix a master appends, on both sides of the socket path limit',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const parent = yield* fs.makeTempDirectoryScoped({ directory: '/tmp' });
            const host = yield* Schema.decodeEffect(Destination)(base);
            const connectIn = (folder: string) => Effect.flatMap(SshClient.make(path.join(parent, folder)), ({ connect }) => connect(host));
            const shortest = (yield* connectIn('f')).controlPath;
            const outcomes = yield* Effect.forEach(
                Array.range(80, 112),
                (length) =>
                    Effect.gen(function* () {
                        const folder = 'f'.repeat(length - shortest.length + 1);
                        const listening = `${path.join(parent, folder, base.name, 'control')}${'x'.repeat(26)}`;
                        yield* fs.makeDirectory(path.dirname(listening), { recursive: true });
                        yield* Effect.ignore(fakeControlMaster(listening));
                        const answered = yield* Effect.flatMap(ChildProcess.make('ssh', ['-F', 'none', '-o', 'ProxyCommand=false', '-S', listening, '-O', 'check', base.name], { stdin: 'ignore' }), Struct.get('exitCode'));
                        return { reached: answered === 0, accepted: yield* Effect.isSuccess(connectIn(folder)) };
                    }).pipe(Effect.scoped),
                { concurrency: 4 },
            );
            assert.deepStrictEqual([Array.sort(Array.dedupe(outcomes.map(Struct.get('reached'))), Order.Boolean), outcomes.filter(({ reached, accepted }) => reached !== accepted)], [[false, true], []]);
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
            Record.map(fields, (field) => Result.isSuccess(Schema.decodeResult(Destination)({ ...base, ...field }))),
            Record.map(fields, () => accepted),
        );
    });
});
