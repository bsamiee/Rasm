import { connect, type NetConnectOpts } from 'node:net';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { make } from '@effect/platform-node/NodeSocketServer';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { assert, it as cases } from '@effect/vitest';
import { ProcessError } from '@rasm/process/errors';
import { runProcess } from '@rasm/process/run';
import { SshCertificate } from '@rasm/ssh/certificate';
import { SshConnection } from '@rasm/ssh/connection';
import { Forward } from '@rasm/ssh/forward';
import { SshKey } from '@rasm/ssh/key';
import { Array, Bytes, Cause, Deferred, Effect, Exit, Fiber, FileSystem, Logger, Option, Path, PlatformError, Predicate, Queue, Redacted, Ref, Result, Schema, Scope, Sink, Stream, Struct, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { Host, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Socket } from 'effect/socket';
import { SecondClientRequest } from '#/second-client';
import { Sshd } from '#/sshd';

// --- [OPERATIONS] ----------------------------------------------------------------------

const connectSocket = Effect.fnUntraced(function* (options: NetConnectOpts, greeting: Uint8Array = new Uint8Array()) {
    const first = yield* Deferred.make<Option.Option<string>>();
    const answers = fromReadable({
        evaluate: () => {
            const socket = connect(options);
            socket.write(greeting);
            return socket;
        },
    });
    const read = Stream.runForEach(answers, (chunk) => Deferred.succeed(first, Option.some(new TextDecoder('latin1').decode(chunk))));
    const closed = yield* read.pipe(Effect.matchEffect({ onSuccess: () => Deferred.succeed(first, Option.some('')), onFailure: () => Deferred.succeed(first, Option.none()) }), Effect.forkScoped);
    return { first: yield* Deferred.await(first), closed: Fiber.join(closed) };
});
const readFirst = (options: NetConnectOpts, greeting?: Uint8Array) => Effect.map(connectSocket(options, greeting), Struct.get('first')).pipe(Effect.scoped);
const hasBanner = (banner: Option.Option<string>) => Option.exists(banner, (line) => line.startsWith('SSH-2.0-'));

// --- [FIXTURES] ------------------------------------------------------------------------

const socks = { greeting: Uint8Array.fromHex('050100'), accepted: '\u0005\u0000' };
const succeeded = { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) } as const;

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('SshConnection', (it) => {
    it.effect.each([{ status: 7 }, { status: 255 }])(
        'fails a command exiting $status with its exit status and output',
        Effect.fnUntraced(function* ({ status }) {
            const sshd = yield* Sshd;
            const client = yield* sshd.client('exits');
            const failed = yield* Effect.flip(client.run(['sh', '-c', `echo printed; echo refused >&2; exit ${status}`]));
            assert.deepStrictEqual(Option.liftPredicate(failed, Schema.is(ProcessError)).pipe(Option.map(Struct.pick(['reason', 'stdout', 'stderr']))), Option.some({ reason: { _tag: 'Exited', code: status }, stdout: 'printed\n', stderr: 'refused\n' } as const));
        }),
    );

    it.effect(
        'hands each line of a command to its caller as it arrives, and at the limit ends the remote process and fails with what it had printed',
        Effect.fnUntraced(function* () {
            const [sshd, lines] = yield* Effect.all([Sshd, Ref.make<readonly string[]>([])]);
            const { connection } = yield* sshd.client('limited');
            const failure = yield* Effect.flip(connection.run(['sh', '-c', 'echo first; sleep 0.2; echo second >&2; exec sleep 7531'], { timeout: '2 seconds', onLine: (line, from) => Ref.update(lines, Array.append(`${from} ${line}`)) }));
            const left = yield* connection.run(['pgrep', '-f', 'sleep 7531'], { accepts: (result) => result.hasExitCode(0, 1) });
            assert.deepStrictEqual([Option.liftPredicate(failure, Schema.is(ProcessError)).pipe(Option.map(({ reason, stdout, stderr }) => [reason._tag, stdout, stderr])), yield* Ref.get(lines), left.lines], [Option.some(['TimedOut', 'first\n', 'second\n']), ['stdout first', 'stderr second'], []]);
        }),
    );

    it.effect(
        'hands a command variables the server does not list, and a redacted one only by the request the server lists',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const client = yield* sshd.client('printed');
            const printed = yield* client.run(['sh', '-c', 'printf "[%s][%s]" "$GREETING" "$SENT"'], { env: { GREETING: 'two words "quoted"', SENT: Redacted.make('secret') } });
            const refused = yield* Effect.flip(client.run(['true'], { env: { UNLISTED: Redacted.make('secret') } }));
            assert.deepStrictEqual([printed, sshd.reasonOf(refused)], ['[two words "quoted"][secret]', 'Refused']);
        }),
    );

    it.effect(
        'sets the variables of a login shell the server accepts, and refuses one it does not by its name',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('login');
            const session = yield* connection.session(undefined, { env: { SENT: 'sent' }, stdin: Stream.make(new TextEncoder().encode('echo "$SENT"\n')) });
            const refused = yield* Effect.flip(connection.session(undefined, { env: { UNLISTED: 'plain' } }));
            assert.deepStrictEqual([yield* session.stdout.pipe(Stream.decodeText, Stream.mkString), refused._tag === 'SshError' && refused.reason], ['sent\n', { _tag: 'Refused', detail: 'env UNLISTED' }]);
        }),
    );

    it.effect.each(['expose', 'fail'] as const)(
        'hands a command the trace of its caller as far as the server takes it, where a variable the server refuses is to %s',
        Effect.fnUntraced(function* (refusedEnv) {
            const sshd = yield* Sshd;
            const { run } = yield* sshd.client('traced', { refusedEnv });
            const span = Tracer.externalSpan({ traceId: '0af7651916cd43dd8448eb211c80319c', spanId: 'b7ad6b7169203331', sampled: true });
            const printed = yield* run(['sh', '-c', 'echo "$TRACEPARENT|$BAGGAGE"']).pipe(Effect.withParentSpan(span), Effect.provideService(HttpTraceContext.CurrentBaggage, new Map([['tenant', { value: 'private' }]])));
            assert.match(printed, /^00-0af7651916cd43dd8448eb211c80319c-[\da-f]{16}-01\|\n$/v);
        }),
    );

    it.effect(
        'delivers a signal to a running command, which names no process of this machine, and reports the command ended by it',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('signaled');
            const session = yield* connection.session(ChildProcess.make('sh', ['-c', 'echo ready; exec sleep 60']));
            yield* session.stdout.pipe(Stream.runHead);
            yield* session.kill({ killSignal: 'SIGUSR1' });
            assert.deepStrictEqual([yield* session.exitStatus, session.pid], [{ _tag: 'Signaled', signal: 'SIGUSR1' }, Number.NaN]);
        }),
    );

    it.effect(
        'ends by kill a command the server forces, to which it lets no signal through',
        Effect.fnUntraced(function* () {
            const [sshd, fs] = yield* Effect.all([Sshd, FileSystem.FileSystem]);
            const [subject, authority] = yield* Effect.all([SshKey.generate(), fs.readFileString(sshd.files.authority)]);
            const certificate = yield* SshCertificate.issue(subject.publicKey, { authority: Redacted.make(authority), keyId: 'forced', principals: ['root'], criticalOptions: { 'force-command': 'cat' } });
            const { connection } = yield* sshd.client('forced', { identity: { _tag: 'PrivateKey', key: subject.privateKey, certificate: certificate.toString() } });
            const session = yield* connection.session(ChildProcess.make('any'));
            yield* session.kill();
            assert.deepStrictEqual(yield* session.exitStatus, succeeded);
        }),
    );

    it.effect(
        'sends a signal alone, leaving the input of a command that handles it open',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('handled');
            const session = yield* connection.session(ChildProcess.make('sh', ['-c', 'trap "t=1" INT; echo ready; until [ "$t" ]; do sleep 0.1; done; cat; exit 3']));
            const lines = yield* Stream.toPull(session.stdout.pipe(Stream.decodeText, Stream.splitLines));
            const ready = yield* lines;
            yield* session.signal('SIGINT');
            yield* Stream.run(Stream.make(new TextEncoder().encode('still read\n')), session.stdin);
            assert.deepStrictEqual([[...ready, ...(yield* lines)], yield* session.exitStatus], [['ready', 'still read'], { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(3) }]);
        }),
    );

    it.effect(
        'leaves the errors of an earlier stage of a pipeline in those of the command where that stage states them',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('staged');
            const errors = yield* Effect.forEach([{}, { stderr: 'pipe' }] as const, (options) => Effect.flatMap(connection.session(ChildProcess.make('sh', ['-c', 'echo refused >&2'], options).pipe(ChildProcess.pipeTo(ChildProcess.make('cat')))), ({ stderr }) => stderr.pipe(Stream.decodeText, Stream.mkString)));
            assert.deepStrictEqual(errors, ['', 'refused\n']);
        }),
    );

    it.effect(
        'resizes an allocated terminal before the command reads its next dimensions',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('terminal');
            const session = yield* connection.session(ChildProcess.make('stty size; read _; stty size', { shell: true }), { pty: { cols: 100, rows: 35 } });
            const first = yield* Deferred.make<string>();
            const lines = yield* session.stdout.pipe(
                Stream.decodeText,
                Stream.splitLines,
                Stream.map((line) => line.trim()),
                Stream.filter((line) => line !== ''),
                Stream.tap((line) => Deferred.succeed(first, line)),
                Stream.runCollect,
                Effect.forkChild,
            );
            yield* Deferred.await(first);
            yield* Effect.andThen(session.resize({ cols: 120, rows: 40 }), Stream.run(Stream.make(new TextEncoder().encode('\n')), session.stdin));
            assert.deepStrictEqual(yield* Effect.all([Fiber.join(lines), session.exitStatus], { concurrency: 'unbounded' }), [['35 100', '40 120'], succeeded]);
        }),
    );

    it.effect(
        'runs the commands written to a login shell in turn and reports its exit',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('shell');
            const typed = yield* Queue.unbounded<Uint8Array>();
            const session = yield* connection.session(undefined, { stdin: Stream.fromQueue(typed) });
            const lines = yield* Stream.toPull(session.stdout.pipe(Stream.decodeText, Stream.splitLines));
            yield* Queue.offer(typed, new TextEncoder().encode('echo first\n'));
            const first = yield* lines;
            yield* Queue.offer(typed, new TextEncoder().encode('echo second; exit 3\n'));
            const second = yield* lines;
            assert.deepStrictEqual([[...first, ...second], yield* session.exitStatus], [['first', 'second'], { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(3) }]);
        }),
    );

    it.effect.each([
        { label: 'in its working folder', command: (folder: string) => ChildProcess.make('pwd', [], { cwd: folder }), printed: (folder: string) => `${folder}\n` },
        { label: 'through a shell with its environment', command: (folder: string) => ChildProcess.make('printf "%s:%s" "$PWD" "$SENT"', { shell: true, cwd: folder, env: { SENT: "it's sent" } }), printed: (folder: string) => `${folder}:it's sent` },
        { label: 'with its input', command: () => ChildProcess.make('tr', ['a-z', 'A-Z'], { stdin: Stream.make(new TextEncoder().encode('sent')) }), printed: () => 'SENT' },
        { label: 'piping its output to another in a folder of its own', command: (folder: string) => ChildProcess.make('printf', ['alpha\nbeta\n']).pipe(ChildProcess.pipeTo(ChildProcess.make('grep beta; pwd', { shell: true, cwd: folder }))), printed: (folder: string) => `beta\n${folder}\n` },
        { label: 'giving a variable to the one command of a pipeline that states it', command: () => ChildProcess.make('printenv', ['SENT'], { env: { SENT: 'sent' } }).pipe(ChildProcess.pipeTo(ChildProcess.make('cat; echo "[$SENT]"', { shell: true }))), printed: () => 'sent\n[]\n' },
        { label: 'piping its errors to another', command: () => ChildProcess.make('sh', ['-c', 'echo refused >&2; echo printed']).pipe(ChildProcess.pipeTo(ChildProcess.make('tr', ['a-z', 'A-Z']), { from: 'stderr' })), printed: () => 'REFUSED\n' },
        { label: 'piping its output and errors to another', command: () => ChildProcess.make('sh', ['-c', 'echo refused >&2; echo printed']).pipe(ChildProcess.pipeTo(ChildProcess.make('tr', ['a-z', 'A-Z']), { from: 'all' })), printed: () => 'REFUSED\nPRINTED\n' },
        { label: 'ignoring its errors', command: () => ChildProcess.make('sh', ['-c', 'echo printed; echo refused >&2'], { stderr: 'ignore' }), printed: () => 'printed\n' },
        { label: 'through a sink over its output', command: () => ChildProcess.make('printf', ['sent'], { stdout: Sink.collect<Uint8Array>().pipe(Sink.map((chunks) => new TextEncoder().encode(new TextDecoder().decode(Bytes.concat(chunks)).toUpperCase()))) }), printed: () => 'SENT' },
    ])(
        'spawns a command on the remote host $label',
        Effect.fnUntraced(function* ({ command, printed }) {
            const sshd = yield* Sshd;
            const [{ connection }, folder] = yield* Effect.all([sshd.client('spawned'), sshd.scratch]);
            assert.strictEqual(yield* connection.spawner.string(command(folder)), printed(folder));
        }),
    );

    it.effect(
        'fails a command whose input fails, before the command ends',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('broken');
            const broken = PlatformError.systemError({ _tag: 'InvalidData', module: 'Test', method: 'read' });
            assert.strictEqual(yield* Effect.flip(connection.spawner.exitCode(ChildProcess.make('sleep', ['60'], { stdin: Stream.fail(broken) }))), broken);
        }),
    );

    it.effect(
        'serves processes, files, and paths of the remote host to a program through one layer',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ connection }, folder] = yield* Effect.all([sshd.client('layered'), sshd.scratch]);
            const program = Effect.gen(function* () {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                yield* fs.writeFileString(path.join(folder, 'note'), 'kept');
                return yield* Effect.map(runProcess(['sh', '-c', 'cat note; hostname'], { cwd: folder }), Struct.get('stdout'));
            });
            assert.strictEqual(yield* Effect.provide(program, connection.layer), `kept${sshd.name}\n`);
        }),
    );

    it.effect.each([
        { label: 'an extra descriptor', command: ChildProcess.make('true', [], { additionalFds: { fd3: { type: 'output' } } }) },
        { label: 'a sink over the errors of an earlier stage', command: ChildProcess.make('true', [], { stderr: Sink.succeed(new Uint8Array()) }).pipe(ChildProcess.pipeTo(ChildProcess.make('cat'))) },
        { label: 'a descriptor of this process', command: ChildProcess.make('true', [], { stdout: 1 }) },
        { label: 'a variable whose name a shell reads as syntax', command: ChildProcess.make('true', [], { env: { 'A=$(id)': '' } }) },
        { label: 'a shell and arguments', command: ChildProcess.make('true', ['a'], { shell: true }) },
    ])(
        'refuses to spawn a command asking for $label as a bad argument',
        Effect.fnUntraced(function* ({ command }) {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('refusals');
            assert.strictEqual((yield* Effect.flip(connection.spawner.exitCode(command))).reason._tag, 'BadArgument');
        }),
    );

    it.effect(
        'runs commands over a control master another process started',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('attached');
            const attached = SshConnection.attach(connection.controlPath, { name: 'attached' });
            const words = Array.make('sh', '-c', 'echo "$SSH_CONNECTION"');
            const mine = yield* sshd.runForStdout(connection)(words);
            const absent = yield* Effect.flip(SshConnection.attach(`${connection.controlPath}.absent`, { name: 'absent' }).start);
            assert.deepStrictEqual([yield* sshd.runForStdout(attached)(words), (yield* attached.info('connection')).length > 0, absent.reason._tag], [mine, true, 'Unreachable']);
        }),
    );

    it.effect(
        'dials a port and a Unix socket the remote host reaches',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ connection }, folder] = yield* Effect.all([sshd.client('dialed'), sshd.scratch]);
            const unix = NetAddress.unixPathAddress(`${folder}/sshd.sock`);
            yield* connection.forward({ _tag: 'Remote', bind: unix, connect: Host.hostPortFromInputUnsafe(sshd.sshEndpoint.dial) });
            const greetings = yield* Effect.forEach([`127.0.0.1:${sshd.sshEndpoint.containerPort}`, unix], (target) => Effect.flatMap(connection.dial(target), (socket) => Socket.toStream(socket).pipe(Stream.decodeText, Stream.runHead)));
            assert.deepStrictEqual(greetings.map(hasBanner), [true, true]);
        }),
    );

    // --- [FORWARDS]

    it.effect(
        'forwards a local port this system chooses to an address the server dials, and stops listening on it with its scope',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('local');
            const [boundAddress, banner] = yield* connection.forwardLocal(`127.0.0.1:${sshd.sshEndpoint.containerPort}`).pipe(
                Effect.map(({ host, port }) => ({ host: Host.formatHost(host), port })),
                Effect.flatMap((bound) => Effect.map(readFirst(bound), (text) => [bound, text] as const)),
                Effect.scoped,
            );
            assert.deepStrictEqual([hasBanner(banner), yield* readFirst(boundAddress)], [true, Option.none()]);
        }),
    );

    it.effect(
        'serves SOCKS on a dynamic forward, and stops serving with its scope',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ connection }, port] = yield* Effect.all([sshd.client('dynamic'), sshd.vacantPort]);
            const address = { host: '127.0.0.1', port };
            const reply = yield* connection.forward({ _tag: 'Dynamic', bind: `127.0.0.1:${port}` }).pipe(Effect.andThen(readFirst(address, socks.greeting)), Effect.scoped);
            assert.deepStrictEqual([reply, yield* readFirst(address, socks.greeting)], [Option.some(socks.accepted), Option.none()]);
        }),
    );

    it.effect(
        'forwards a remote port the server allocates for port 0 to an address this machine dials, and ends it with its scope',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ connection }, folder, scope] = yield* Effect.all([sshd.client('remote'), fs.makeTempDirectoryScoped(), Effect.flatMap(Effect.scope, Scope.fork)]);
            const local = yield* make({ host: '127.0.0.1', port: 0 });
            const { port } = yield* Effect.fromOption(Option.liftPredicate(local.address, NetAddress.isInetAddress));
            yield* local
                .run((socket) =>
                    Effect.andThen(socket.reader, socket.writer).pipe(
                        Effect.flatMap((writer) => writer.write('answered')),
                        Effect.scoped,
                    ),
                )
                .pipe(Effect.forkScoped);
            const { bind } = yield* Scope.provide(connection.forward({ _tag: 'Remote', connect: `127.0.0.1:${port}` }), scope);
            const socketAddress = { path: path.join(folder, 'through') };
            const warnings = yield* Queue.unbounded<string>();
            const logger = Logger.make(({ logLevel, cause }) => Queue.offerUnsafe(warnings, `${logLevel} ${Cause.pretty(cause)}`));
            yield* Effect.provide(connection.forward({ _tag: 'Local', bind: socketAddress.path, connect: bind }), Logger.layer([logger]));
            const answer = yield* readFirst(socketAddress);
            const warningCount = yield* Queue.size(warnings);
            yield* Scope.close(scope, Exit.void);
            const late = yield* readFirst(socketAddress);
            assert.deepStrictEqual([answer, warningCount, Option.exists(late, (text) => text.length > 0)], [Option.some('answered'), 0, false]);
            assert.match(yield* Queue.take(warnings), /^Warn .*remote: refused \(2 Connection refused\)/v);
        }),
    );

    it.effect(
        'refuses a local forward on a port a live forward binds',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('bound');
            const bound = yield* connection.forward({ _tag: 'Local', connect: `127.0.0.1:${sshd.sshEndpoint.containerPort}` });
            assert.strictEqual(sshd.reasonOf(yield* Effect.flip(connection.forward(bound))), 'Refused');
        }),
    );

    it.effect(
        'ends the forward of a killed process, and the connections it carried, with that process',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ folder }, socketFolder] = yield* Effect.all([sshd.client('owned'), fs.makeTempDirectoryScoped()]);
            const socketAddress = { path: path.join(socketFolder, 'bound') };
            const forward = Forward.cases.Local.make({ bind: NetAddress.unixPathAddress(socketAddress.path), connect: Host.hostPortUnsafe(NetAddress.ipv4Loopback, sshd.sshEndpoint.containerPort) });
            const request = yield* Schema.encodeEffect(SecondClientRequest)({ folder, destination: sshd.destination('owned'), forward: Option.some(forward), calls: 1, command: ['true'] });
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'second-client.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            yield* peer.stdout.pipe(Stream.runHead);
            const socket = yield* connectSocket(socketAddress);
            yield* peer.kill({ killSignal: 'SIGKILL' });
            yield* socket.closed;
            assert.deepStrictEqual([hasBanner(socket.first), yield* readFirst(socketAddress)], [true, Option.none()]);
        }),
    );
});

cases.layer(layer, { excludeTestServices: true })('Forward', (schema) => {
    schema.effect.each([
        { _tag: 'Remote', flag: '-R', ends: ['127.0.0.1:0', '127.0.0.1:22'], accepted: true },
        { _tag: 'Local', flag: '-L', ends: ['127.0.0.1:1', '127.0.0.1:22'], accepted: true },
        { _tag: 'Local', flag: '-L', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { _tag: 'Remote', flag: '-R', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { _tag: 'Dynamic', flag: '-D', ends: ['127.0.0.1:0'], accepted: false },
        { _tag: 'Dynamic', flag: '-D', ends: ['127.0.0.1:1'], accepted: true },
    ] as const)(
        'decides a $_tag forward over $ends as the OpenSSH client does',
        Effect.fnUntraced(function* ({ _tag, flag, ends: [bind, target], accepted }) {
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const exitCode = yield* spawner.exitCode(ChildProcess.make('ssh', ['-F', 'none', '-G', flag, [bind, target].filter(Predicate.isNotUndefined).join(':'), 'somehost'], { stdin: 'ignore' }));
            const decoded = Schema.decodeUnknownResult(Forward)({ _tag, bind, connect: target });
            assert.deepStrictEqual([exitCode === 0, Result.isSuccess(decoded)], [accepted, accepted]);
        }),
    );
});
