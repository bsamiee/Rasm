import * as NodeServices from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import type { Action } from '@rasm/agent-policy/action';
import { Policy } from '@rasm/agent-policy/policy';
import { Shell } from '@rasm/shell/shell';
import { Array, Cause, Deferred, Effect, Exit, Fiber, FileSystem, Layer, MutableRef, Option, Path, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';

// --- [CONSTANTS] -----------------------------------------------------------------------

const variables = { PATH: '/usr/bin:/bin', GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null', GIT_AUTHOR_NAME: 'suite', GIT_AUTHOR_EMAIL: 'suite@example.invalid', GIT_COMMITTER_NAME: 'suite', GIT_COMMITTER_EMAIL: 'suite@example.invalid' };
const caller = { call: 'call', agent: Option.none<string>() };
const respelled = [
    { name: 'a short flag renamed long inside a cluster keeps the value of the flag beside it', row: { program: 'grep', rename: { '-i': '--ignore-case' } }, asked: 'grep -ie PATTERN lines' },
    { name: 'a renamed flag keeps a value no reading of the script knows', row: { program: 'grep', rename: { '--regexp': '-e' } }, asked: 'grep --regexp="$(cat needle)" lines' },
] as const;
const written = [
    { name: 'a drop takes a flag whose value no reading of the script knows', row: { program: 'grep', drop: ['--exclude-dir'] }, asked: 'grep --exclude-dir="$(cat skip)" -r x .', ran: 'grep -r x .' },
    { name: 'an ensure lands after the subcommand, past a flag value that spells it', row: { program: 'git', path: ['log'], ensure: ['--oneline'] }, asked: 'git -C log log -p', ran: 'git -C log log --oneline -p' },
    { name: 'an ensure lands once on a statement each pass of a loop reaches', row: { program: 'grep', ensure: ['-i'] }, asked: 'for f in a b; do grep x "$f"; done', ran: 'for f in a b; do grep -i x "$f"; done' },
] as const;
const paths = new Policy({
    patch: { program: 'zzpm', path: ['patch'], deny: 'copies a package into the tree', values: { instead: 'set the package option' } },
    sub: { program: 'sort', path: ['sub'], deny: 'names a file', values: { instead: 'sort another' } },
});
const rewrites = new Policy({
    once: { program: 'tr', decide: ({ operands }) => Array.take(Array.getSomes(operands.filter(({ word }) => word.spells('a')).map(({ word }) => word.node)), 1).map((word) => Policy.Verdict.Edit({ apply: (editor) => [editor.replace(word, ['b'])] })) },
    ping: { program: 'ping', decide: ({ head }) => Option.toArray(head).map((word) => Policy.Verdict.Edit({ apply: (editor) => [editor.replace(word, ['pong'])] })) },
    pong: { program: 'pong', decide: ({ head }) => Option.toArray(head).map((word) => Policy.Verdict.Edit({ apply: (editor) => [editor.replace(word, ['ping'])] })) },
    behind: {
        program: 'pong',
        decide: () => [Policy.Verdict.Run({ mode: 'background', subject: 'pong', reason: 'runs behind the turn' }), Policy.Verdict.Note({ subject: 'pong', reason: 'saw pong', once: 'call' })],
    },
});
const notes = new Policy({
    tail: {
        program: 'tail',
        decide: () => [
            Policy.Verdict.Note({ subject: 'tail', reason: 'each agent', once: 'agent' }),
            Policy.Verdict.Note({ subject: 'tail', reason: 'the session', once: 'session' }),
            Policy.Verdict.Note({ subject: 'tail', reason: 'same', once: 'agent' }),
            Policy.Verdict.Note({ subject: 'tail', reason: 'same', once: 'session' }),
        ],
    },
    first: { program: 'sleep', decide: () => [Policy.Verdict.Run({ mode: 'background', subject: 'sleep', reason: 'first' })] },
    second: { program: 'sleep', decide: () => [Policy.Verdict.Run({ mode: 'background', subject: 'sleep', reason: 'second' })] },
});
const stated = new Policy({ 'git.stash': { program: 'git', path: ['stash'], deny: 'hides work' }, 'git.revert': { program: 'git', path: ['revert'], deny: 'undoes work' } });
const replaced = new Policy({ 'git.stash': null, 'git.revert': { program: 'git', path: ['revert'], deny: 'is replaced', values: { instead: 'read the new row' } } });
const kinds = new Policy({ look: { action: 'Read', subject: 'held file', deny: 'is held', values: { instead: 'read another' } } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const environment = (cwd: string = import.meta.dirname) =>
    Effect.map(
        Shell.use((shell) => shell.dialect({ shell: '/bin/bash', environment: { PATH: variables.PATH }, timeout: '1 minute' })),
        (dialect) => ({ dialect, cwd }),
    );
const shell = (command: string, agent: Action['agent'] = Option.none()): Action => ({ _tag: 'Shell', call: command, agent, command, run: 'foreground' });
const printed = (command: string, cwd: string) =>
    ChildProcessSpawner.ChildProcessSpawner.use((spawner) => Effect.flatMap(spawner.spawn(ChildProcess.make('/bin/bash', ['-c', command], { cwd, env: variables, extendEnv: false })), (handle) => Effect.all([handle.all.pipe(Stream.decodeText, Stream.mkString), handle.exitCode])).pipe(Effect.scoped));
const held = (entered: Deferred.Deferred<void>, later: MutableRef.MutableRef<boolean>) =>
    new Policy({
        held: { program: 'true', decide: () => Deferred.succeed(entered, undefined).pipe(Effect.andThen(Effect.never), Effect.as([])) },
        later: {
            program: 'true',
            decide: () =>
                Effect.as(
                    Effect.sync(() => MutableRef.set(later, true)),
                    [],
                ),
        },
    });
const ran = (policy: Policy, command: string, cwd?: string) => Effect.map(policy.decide(shell(command), environment(cwd)), (decision) => (decision._tag === 'Rewrite' && decision.action._tag === 'Shell' ? [decision.action.command, decision.action.run] : [decision._tag]));
const heard = (policy: Policy, agent: Option.Option<string>) => Effect.map(policy.decide(shell('tail f', agent), environment()), (decision) => decision.notes.map(({ reason }) => reason));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Shell.make({ processor }).pipe(Layer.effect(Shell), Layer.provideMerge(NodeServices.layer)), { excludeTestServices: true })('policy', (suite) => {
    suite.effect.each(respelled)('$name', ({ row, asked }) =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const cwd = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
            yield* Effect.all([fs.writeFileString(path.join(cwd, 'lines'), 'pattern\nPATTERN\nother\n'), fs.writeFileString(path.join(cwd, 'needle'), 'PATTERN\n')]);
            const [command = asked] = yield* ran(new Policy({ respell: row }), asked, cwd);
            assert.notStrictEqual(command, asked);
            assert.deepStrictEqual(yield* printed(command, cwd), yield* printed(asked, cwd));
        }).pipe(Effect.scoped),
    );
    suite.effect.each(written)('$name', ({ row, asked, ran: expected }) => Effect.map(ran(new Policy({ respell: row }), asked), (found) => assert.deepStrictEqual(found, [expected, 'foreground'])));
    suite.effect('a path names subcommands and operands before the end of options', () =>
        Effect.gen(function* () {
            const policy = new Policy(paths);
            assert.deepStrictEqual([yield* ran(policy, 'zzpm -v patch left-pad'), yield* ran(policy, 'sort -- sub')], [['Deny'], ['Allow']]);
        }),
    );
    suite.effect('a rewrite settles in as many passes as its rule needs, and one that cannot settle runs the call as written', () =>
        Effect.gen(function* () {
            const policy = new Policy(rewrites);
            const reverted = yield* policy.decide(shell('ping h'), environment());
            assert.deepStrictEqual(yield* ran(policy, 'tr a a a'), ['tr b b b', 'foreground']);
            assert.deepStrictEqual([reverted._tag, reverted.notes, reverted.faults.length], ['Allow', [], 1]);
            assert.match(reverted.faults.join('\n'), /^ping, pong: rewrites undo each other/u);
        }),
    );
    suite.effect('a note is told once per scope, an agent forgets its own, and a cleared policy forgets all', () =>
        Effect.gen(function* () {
            const [policy, main, other] = [new Policy(notes), Option.none<string>(), Option.some('other')];
            const told = [yield* heard(policy, main), yield* heard(policy, main), yield* heard(policy, other)];
            yield* policy.forget(main);
            const forgotten = [yield* heard(policy, main), yield* heard(policy, other)];
            yield* policy.clear();
            const cleared = yield* heard(policy, other);
            const moved = yield* policy.decide(shell('sleep 5'), environment());
            assert.deepStrictEqual(told, [['each agent', 'the session', 'same'], [], ['each agent', 'same']]);
            assert.deepStrictEqual(forgotten, [['each agent', 'same'], []]);
            assert.deepStrictEqual(cleared, ['each agent', 'the session', 'same']);
            assert.deepStrictEqual(moved.notes, [
                { rules: ['first'], subject: 'sleep', reason: 'first', values: {}, next: Option.none() },
                { rules: ['second'], subject: 'sleep', reason: 'second', values: {}, next: Option.none() },
            ]);
        }),
    );
    suite.effect('a later table replaces a row by name and removes one with null', () =>
        Effect.gen(function* () {
            const policy = new Policy(stated, replaced);
            const refused = yield* policy.decide(shell('git revert HEAD'), environment());
            assert.deepStrictEqual([yield* ran(new Policy(stated), 'git stash'), yield* ran(policy, 'git stash')], [['Deny'], ['Allow']]);
            assert.deepStrictEqual(refused, { _tag: 'Deny', reasons: [{ rules: ['git.revert'], subject: 'git revert', reason: 'is replaced', values: { instead: 'read the new row' }, next: Option.none() }], notes: [], faults: [] });
        }),
    );
    suite.effect('a decision interrupted inside a rule ends interrupted and runs no later rule', () =>
        Effect.gen(function* () {
            const [entered, later] = [yield* Deferred.make<void>(), MutableRef.make(false)];
            const deciding = yield* Effect.forkChild(held(entered, later).decide(shell('true'), environment()));
            yield* Deferred.await(entered).pipe(Effect.timeoutOrElse({ duration: '1 minute', orElse: () => Effect.fail(new Cause.UnknownError(entered, 'the decision never reached rule held')) }));
            yield* Fiber.interrupt(deciding);
            assert.deepStrictEqual([Exit.hasInterrupts(yield* Fiber.await(deciding)), MutableRef.get(later)], [true, false]);
        }),
    );
    suite.effect('a row over another kind of act judges it alone', () =>
        Effect.gen(function* () {
            const policy = new Policy(kinds);
            const refused = yield* policy.decide({ ...caller, _tag: 'Read', path: '/held' }, environment());
            assert.deepStrictEqual(refused, { _tag: 'Deny', reasons: [{ rules: ['look'], subject: 'held file', reason: 'is held', values: { instead: 'read another' }, next: Option.none() }], notes: [], faults: [] });
            assert.deepStrictEqual([policy.appliesTo('Read'), policy.appliesTo('Shell')], [true, false]);
        }),
    );
});
