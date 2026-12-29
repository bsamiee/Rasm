import { assert } from '@effect/vitest';
import { SshCertificate } from '@rasm/ssh/certificate';
import { SshKey } from '@rasm/ssh/key';
import { Container } from '@rasm/testing/server/container';
import { Context, Effect, FileSystem, Layer, Redacted } from 'effect';
import { ChildProcess } from 'effect/process';
import { GenericContainer } from 'testcontainers';
import manifest from '#/package.json' with { type: 'json' };
import { Sshd } from '#/sshd';

// --- [TYPES] ---------------------------------------------------------------------------

class PowerShell extends Context.Service<PowerShell>()('@rasm/test-ssh/powershell.test/PowerShell', {
    make: Effect.gen(function* () {
        const [sshd, fs] = yield* Effect.all([Sshd, FileSystem.FileSystem]);
        const [subject, authority] = yield* Effect.all([SshKey.generate(), fs.readFileString(sshd.files.authority)]);
        const certificate = yield* SshCertificate.issue(subject.publicKey, { authority: Redacted.make(authority), keyId: 'recorded', principals: ['root'], criticalOptions: { 'force-command': 'printf %s "$SSH_ORIGINAL_COMMAND"' } });
        const { connection } = yield* sshd.client('recorded', { shell: 'powershell', identity: { _tag: 'PrivateKey', key: subject.privateKey, certificate } });
        const container = yield* Container.start(() => new GenericContainer(manifest.nx.metadata.docker.images.powershell).withEntrypoint(['sleep']).withCommand(['infinity']));
        yield* Effect.promise(() => container.exec(['mkdir', "/tmp/it's here"]));
        return {
            run: Effect.fnUntraced(function* (command: ChildProcess.Command) {
                const line = yield* connection.spawner.string(command);
                const { stdout, exitCode } = yield* Effect.promise(() => container.exec(['pwsh', '-NoProfile', '-c', line]));
                return { stdout, exitCode };
            }),
        };
    }),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('SshConnection to a host whose login shell is PowerShell', (it) => {
    it.layer(Layer.effect(PowerShell, PowerShell.make), { timeout: '5 minutes' })((shell) => {
        shell.effect.each([
            { label: 'the exit code of a program', command: ChildProcess.make('sh', ['-c', 'echo printed; exit 7']), ended: { stdout: 'printed\n', exitCode: 7 } },
            { label: 'a failure for a program the host lacks', command: ChildProcess.make('missing-program'), ended: { stdout: '', exitCode: 1 } },
            { label: 'success for a program that ends well', command: ChildProcess.make('printf', ['%s ', "it's", '"quoted"', '$HOME `n']), ended: { stdout: 'it\'s "quoted" $HOME `n ', exitCode: 0 } },
            { label: 'the folder and variable of a program', command: ChildProcess.make('sh', ['-c', 'pwd; echo "$NAMED"; exit 3'], { cwd: "/tmp/it's here", env: { NAMED: "two 'words'" } }), ended: { stdout: "/tmp/it's here\ntwo 'words'\n", exitCode: 3 } },
            { label: 'a failure, and no run, in a folder the host lacks', command: ChildProcess.make('printf', ['ran'], { cwd: '/tmp/absent' }), ended: { stdout: '', exitCode: 1 } },
            { label: 'the code a script of the login shell exits with', command: ChildProcess.make('Write-Output "$env:NAMED $(1 + 1)"; exit 5', { shell: true, env: { NAMED: 'sum' } }), ended: { stdout: 'sum 2\n', exitCode: 5 } },
            {
                label: 'the last code of a pipeline, each stage in its own folder with its own variables',
                command: ChildProcess.make('sh', ['-c', String.raw`printf "%s\n" "$NAMED"`], { env: { NAMED: 'first' } }).pipe(ChildProcess.pipeTo(ChildProcess.make('sh', ['-c', 'cat; echo "[$NAMED]"; pwd; exit 4'], { cwd: "/tmp/it's here" }))),
                ended: { stdout: "first\n[]\n/tmp/it's here\n", exitCode: 4 },
            },
        ])(
            'answers $label',
            Effect.fnUntraced(function* ({ command, ended }) {
                const powershell = yield* PowerShell;
                assert.deepStrictEqual(yield* powershell.run(command), ended);
            }),
        );
    });
});
