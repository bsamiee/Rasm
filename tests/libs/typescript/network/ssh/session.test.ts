import { assert, it } from '@effect/vitest';
import { SshClient } from '@rasm/ssh/client';
import { Bytes, Deferred, Effect, Fiber, FileSystem, Option, Path, PlatformError, Sink, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { layerSshd, Sshd } from '#/sshd';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layerSshd, { excludeTestServices: true, concurrent: true })('sessions and spawner', (methods) => {
    methods.effect(
        'uses the supplied known_hosts file for host verification',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, dir] = yield* Effect.all([sshd.client, fs.makeTempDirectoryScoped()]);
            const knownPath = path.join(dir, 'known_hosts');
            const hostEntry = `[${sshd.served.dial.host}]:${sshd.served.dial.port} ${sshd.trusted}\n`;
            yield* fs.writeFileString(knownPath, hostEntry);
            const knownHost = yield* sshd.hostFor('known-trust', { trust: { _tag: 'KnownHosts', files: [knownPath] } });
            assert.strictEqual((yield* ssh.run(knownHost, ['echo', 'known-ok'])).trim(), 'known-ok');
        }),
    );

    methods.effect(
        'preserves a learned host key across config changes and reconnects',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const { ssh, folder } = yield* sshd.client;
            const tofuHost = yield* sshd.hostFor('tofu-trust', { trust: { _tag: 'AcceptNew' } });
            const known = path.join(folder, tofuHost.name, 'tofu_hosts');
            assert.strictEqual((yield* ssh.run(tofuHost, ['echo', 'tofu-1'])).trim(), 'tofu-1');
            const learned = yield* fs.readFileString(known);
            assert.include(learned, sshd.trusted);
            const changed = yield* sshd.hostFor('tofu-trust', { trust: { _tag: 'AcceptNew' }, keepalive: { interval: 5000, count: 3 } });
            yield* ssh.terminate(tofuHost);
            yield* ssh.configure(changed);
            assert.strictEqual((yield* ssh.run(changed, ['echo', 'tofu-2'])).trim(), 'tofu-2');
            assert.strictEqual(yield* fs.readFileString(known), learned);
        }),
    );

    methods.effect(
        'runs a command through its configured ProxyCommand',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { ssh } = yield* sshd.client;
            const proxyHost = yield* sshd.hostFor('proxy-cmd', { route: { _tag: 'ProxyCommand', command: ['nc', sshd.served.dial.host, `${sshd.served.dial.port}`] } });
            assert.strictEqual((yield* ssh.run(proxyHost, ['echo', 'proxy-ok'])).trim(), 'proxy-ok');
        }),
    );

    methods.effect(
        'streams stdin, stdout, stderr, and command exit',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.hostFor('mux-exec')]);
            const execSession = yield* ssh.exec(host, ['sh', '-c', 'cat; echo err-line >&2'], { stdin: 'pipe' });
            yield* execSession.write(new TextEncoder().encode('hello-mux\n'));
            yield* execSession.eof;
            const [out, err, code] = yield* Effect.all([execSession.stdout.pipe(Stream.decodeText, Stream.mkString), execSession.stderr.pipe(Stream.decodeText, Stream.mkString), execSession.exit], { concurrency: 'unbounded' });
            assert.strictEqual(out, 'hello-mux\n');
            assert.strictEqual(err, 'err-line\n');
            assert.deepStrictEqual(code, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) });
        }),
    );

    methods.effect(
        'delivers a signal to a running remote command and reports its termination',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.hostFor('mux-signal')]);
            const signaledSession = yield* ssh.exec(host, ['sh', '-c', 'echo ready; exec sleep 60'], { stdin: 'pipe' });
            const ready = yield* Deferred.make<string>();
            const signalOutput = yield* Effect.forkChild(
                signaledSession.stdout.pipe(
                    Stream.decodeText,
                    Stream.splitLines,
                    Stream.tap((line) => Deferred.succeed(ready, line)),
                    Stream.runDrain,
                ),
            );
            assert.strictEqual((yield* Deferred.await(ready)).trim(), 'ready');
            yield* signaledSession.signal('SIGTERM');
            const signaledExit = yield* signaledSession.exit;
            yield* Fiber.join(signalOutput);
            assert.deepStrictEqual(signaledExit, { _tag: 'Signaled', signal: 'SIGTERM' });
        }),
    );

    methods.effect(
        'resizes an allocated PTY before the command reads its next dimensions',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.hostFor('mux-pty')]);
            const ptySession = yield* ssh.exec(host, ['sh', '-c', 'stty size; read _; stty size'], { pty: { term: 'xterm-256color', cols: 100, rows: 35 }, stdin: 'pipe' });
            const firstSize = yield* Deferred.make<string>();
            const ptyLines = yield* Effect.forkChild(
                ptySession.stdout.pipe(
                    Stream.decodeText,
                    Stream.splitLines,
                    Stream.tap((line) => Deferred.succeed(firstSize, line)),
                    Stream.runCollect,
                ),
            );
            assert.strictEqual((yield* Deferred.await(firstSize)).trim(), '35 100');
            yield* ptySession.resize({ cols: 120, rows: 40 });
            yield* ptySession.write(new TextEncoder().encode('\n'));
            const [collectedPty, ptyCode] = yield* Effect.all([Fiber.join(ptyLines), ptySession.exit], { concurrency: 'unbounded' });
            assert.deepStrictEqual(ptyCode, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) });
            assert.deepStrictEqual(
                collectedPty.map((line) => line.trim()).filter((line) => line !== ''),
                ['35 100', '40 120'],
            );
        }),
    );

    methods.effect(
        'runs commands in an interactive shell and reports its exit',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.hostFor('mux-shell')]);
            const shellSession = yield* ssh.shell(host);
            yield* shellSession.write(new TextEncoder().encode('echo shell-alive\nexit 0\n'));
            yield* shellSession.eof;
            const [shellOut, shellCode] = yield* Effect.all([shellSession.stdout.pipe(Stream.decodeText, Stream.mkString), shellSession.exit], { concurrency: 'unbounded' });
            assert.deepStrictEqual(shellCode, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) });
            assert.isTrue(shellOut.includes('shell-alive'));
        }),
    );

    methods.effect(
        'reports a live master and terminates it on request',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.hostFor('mux-lifecycle')]);
            yield* ssh.run(host, ['true']);
            const pid = yield* ssh.status(host);
            assert.isTrue(Option.isSome(pid));
            const connInfo = yield* ssh.info(host, 'connection');
            assert.isTrue(connInfo.length > 0);
            yield* ssh.terminate(host);
            assert.isTrue(Option.isNone(yield* ssh.status(host)));
        }),
    );

    methods.effect(
        'closes a scoped client connection when its scope ends',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const host = yield* sshd.hostFor('scoped-master');
            const ssh = yield* Effect.scoped(
                Effect.gen(function* () {
                    const scoped = yield* SshClient.makeScoped('test-ssh-');
                    assert.strictEqual(yield* scoped.run(host, ['echo', 'scoped-ok']), 'scoped-ok\n');
                    assert.isTrue(Option.isSome(yield* scoped.status(host)));
                    return scoped;
                }),
            );
            assert.deepStrictEqual(yield* ssh.status(host), Option.none());
        }),
    );

    methods.effect(
        'runs Effect ChildProcess StandardCommand and PipedCommand remotely via ssh.spawner and ssh.spawnerLayer',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('spawner'), sshd.scratch]);
            const spawner = ssh.spawner(host);
            const pwdOut = yield* spawner.string(ChildProcess.make('pwd', [], { cwd: dir }));
            assert.strictEqual(pwdOut.trim(), dir);
            const shellOut = yield* spawner.string(ChildProcess.make('printf "%s:%s" "$PWD" "$CUSTOM_VAR"', { shell: true, cwd: dir, env: { CUSTOM_VAR: 'from-env' } }));
            assert.strictEqual(shellOut, `${dir}:from-env`);
            const piped = ChildProcess.make('printf', ['alpha\nbeta\ngamma\n']).pipe(ChildProcess.pipeTo(ChildProcess.make('grep', ['beta'])));
            const pipedOut = yield* spawner.string(piped);
            assert.strictEqual(pipedOut.trim(), 'beta');
            const stderrPiped = ChildProcess.make('sh', ['-c', 'echo to-err >&2; echo to-out']).pipe(ChildProcess.pipeTo(ChildProcess.make('tr', ['a-z', 'A-Z']), { from: 'stderr' }));
            assert.strictEqual((yield* spawner.string(stderrPiped)).trim(), 'TO-ERR');
            const ignored = yield* spawner.string(ChildProcess.make('sh', ['-c', 'echo visible; echo hidden >&2'], { stderr: 'ignore' }));
            assert.strictEqual(ignored.trim(), 'visible');
            const transduced = yield* spawner.string(
                ChildProcess.make('printf', ['hello'], {
                    stdout: Sink.collect<Uint8Array>().pipe(Sink.map((chunks) => new TextEncoder().encode(new TextDecoder().decode(Bytes.concat(chunks)).toUpperCase()))),
                }),
            );
            assert.strictEqual(transduced, 'HELLO');
            const layerOut = yield* Effect.scoped(
                Effect.gen(function* () {
                    const service = yield* ChildProcessSpawner.ChildProcessSpawner;
                    const handle = yield* service.spawn(ChildProcess.make('echo', ['via-spawner-layer']));
                    return yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' });
                }),
            ).pipe(Effect.provide(ssh.spawnerLayer(host)));
            assert.deepStrictEqual([layerOut[0].trim(), layerOut[1]], ['via-spawner-layer', 0]);
            const badFd = yield* Effect.flip(spawner.exitCode(ChildProcess.make('true', [], { additionalFds: { fd3: { type: 'output' } } })));
            assert.isTrue(PlatformError.isPlatformError(badFd) && badFd.reason._tag === 'BadArgument');
        }),
    );
});
