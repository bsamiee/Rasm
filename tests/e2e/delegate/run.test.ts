import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { PluginLayout } from '@rasm/claude-mods/plugin/layout';
import { ProcessTable } from '@rasm/process/table';
import { HeadlessSession } from '@rasm/testing-claude-mods/headless-session';
import { serveModel } from '@rasm/testing-claude-mods/serve-model';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Array, Effect, FileSystem, Layer, Record, Schedule, Schema, Stream, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ASKED = /^run (?<inputs>\[.*\])$/mv;
const PLUGIN = join(import.meta.dirname, '../../../.artifacts/vite/@rasm/delegate');
const REPORT = /<result>(?<report>[\s\S]*?)<\/result>/gv;
const RUN = 'mcp__delegate__run';

// --- [TYPES] ---------------------------------------------------------------------------

const Inputs = Schema.fromJsonString(Schema.Array(Schema.Record(Schema.String, Schema.Json)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInputs = Schema.decodeSync(Inputs);
const decodePid = Schema.decodeEffect(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(1)));
const encodeInputs = Schema.encodeSync(Inputs);

// --- [FIXTURES] ------------------------------------------------------------------------

const run = Effect.fnUntraced(function* ({
    programs,
    commands,
    env,
    plugins = [],
}: {
    readonly programs: Record.ReadonlyRecord<string, string>;
    readonly commands: readonly { readonly command: string; readonly timeout?: string; readonly quiet?: string }[];
    readonly env?: Record.ReadonlyRecord<string, string>;
    readonly plugins?: readonly string[];
}) {
    const fs = yield* FileSystem.FileSystem;
    const home = yield* fs.makeTempDirectoryScoped();
    yield* Effect.forEach(Record.toEntries(programs), ([name, body]) => fs.writeFileString(join(home, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 }), { discard: true });
    const model = yield* serveModel(({ unanswered }) => {
        const inputs = ASKED.exec(unanswered)?.groups?.['inputs'];
        return inputs === undefined ? undefined : Effect.succeed({ toolUses: decodeInputs(inputs).map((input) => ({ name: RUN, input })) });
    });
    const session = yield* HeadlessSession.make({ plugins: [PLUGIN, ...plugins], home, flags: ['--allowedTools', RUN], env: { ...model.env, ...env } });
    yield* session.prompt(`run ${encodeInputs(commands.map((input) => ({ description: input.command, timeout: '1 minute', ...input })))}`);
    const matched = (pattern: RegExp, format: (match: RegExpExecArray) => string) =>
        Stream.fromQueue(model.requests).pipe(
            Stream.flatMap(({ unanswered }) => Stream.fromIterable(unanswered.matchAll(pattern))),
            Stream.map(format),
            Stream.take(commands.length),
            Stream.runCollect,
        );
    return {
        folder: home,
        pid: session.pid,
        worker: (name: string) => fs.readFileString(join(home, `${name}.pid`)).pipe(Effect.flatMap((text) => decodePid(text.trim()))),
        answers: matched(/^(?:started|.* failed:) .*$/gmv, ([answer]) => answer.replace(/ as agent \w+/v, ' as agent ID').replace(/(?<=: started no agent for \w+: ).*(?=, \d)/v, 'REASON')),
        reports: matched(REPORT, ({ groups }) =>
            (groups?.['report'] ?? '')
                .replace(/ after \d[^\n]*/v, ' after T')
                .replace(/(?<=unchanged at ).*?(?= of cpu)/v, 'T')
                .replace(/(?<=last write to )\S+\/(?<file>\w+) at \S+/v, '$<file> at T'),
        ).pipe(Effect.map((reports) => reports.toSorted())),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.provideMerge(ProcessTable.layer, layer), { excludeTestServices: true })('an external command run as an agent', (suite) => {
    suite.effect(
        'reports how it ended, on which model, what it wrote and what it said last, and leaves no program behind',
        Effect.fnUntraced(function* () {
            const session = yield* run({
                programs: { answers: `echo '{"status":"ok","items":[1,2]}' >"$2"; echo done`, breaks: 'seq 1 20000 >&2; echo "boom at the end" >&2; echo >&2; exit 3', codex: 'echo reviewed', stalls: 'echo $$ >stalls.pid; echo waiting; sleep 0.1; exec sleep 60 3>held', waits: 'echo $$ >waits.pid; exec sleep 60' },
                env: { GIT_DISCOVERY_ACROSS_FILESYSTEM: '1' },
                commands: [
                    { command: '> log ./answers --model=red out.json' },
                    { command: './breaks -m blue --model=red' },
                    { command: "./codex -c key=value exec --sandbox read-only -m gold 'look at it'" },
                    { command: './stalls -- -m ignored', quiet: '2 seconds' },
                    { command: 'git commit -m fix' },
                    { command: './waits -mblue --model --verbose', timeout: '3 seconds' },
                ],
            });

            assert.deepStrictEqual(yield* session.reports, [
                'answers on red exited 0 after T\nwrote log, 5 B, text done\nwrote out.json, 30 B, fields status ok and items 2 items',
                'breaks on blue exited 3 after T\nlast stderr line: boom at the end',
                'codex exec on gold exited 0 after T',
                'git commit exited 128 after T\nlast stderr line: fatal: not a git repository (or any of the parent directories): .git',
                'stalls ended idle after T\n1 process held unchanged at T of cpu time over 2s\nlast write to stdout at T',
                'waits ended at its timeout after T',
            ]);

            const workers = yield* Effect.all([session.worker('stalls'), session.worker('waits')]);
            const running = yield* ProcessTable.use(Struct.get('processes'));

            assert.isFalse(running.some(({ pid }) => workers.includes(pid)));
        }),
        { timeout: 90_000 },
    );

    suite.effect(
        'reattaches after its waiter is killed and reports the original worker’s result',
        Effect.fnUntraced(function* () {
            const [fs, table] = yield* Effect.all([FileSystem.FileSystem, ProcessTable]);
            const session = yield* run({ programs: { builds: 'echo $$ >>builds.pid; until [ -e go ]; do sleep 0.2; done; echo $$ >"$1"' }, commands: [{ command: './builds out' }] });
            const supervisor = join(PLUGIN, PluginLayout.supervisor);
            const children = Effect.map(table.processes, (rows) => rows.filter(({ parentPid, commandLine }) => parentPid === session.pid && commandLine.endsWith(` ${supervisor}`)).map(Struct.pick(['pid', 'instance'])));
            const waiter = (previous?: number) =>
                Stream.fromEffectSchedule(children, Schedule.spaced('100 millis')).pipe(
                    Stream.sliding(2),
                    Stream.map((samples) => Array.intersection(Array.headNonEmpty(samples), Array.lastNonEmpty(samples))),
                    Stream.filter((rows) => rows.length === 1 && rows[0]?.pid !== previous),
                    Stream.runHead,
                    Effect.flatMap(Effect.fromOption),
                    Effect.timeout('10 seconds'),
                );
            const worker = yield* session.worker('builds').pipe(Effect.retry(Schedule.spaced('50 millis')), Effect.timeout('10 seconds'));
            const first = yield* waiter();
            yield* table.signal(first, 'SIGKILL');
            yield* waiter(first[0]?.pid);
            yield* fs.writeFileString(join(session.folder, 'go'), '');

            const reports = yield* session.reports;
            assert.strictEqual(yield* session.worker('builds'), worker);
            assert.strictEqual(yield* fs.readFileString(join(session.folder, 'out')), `${worker}\n`);
            assert.deepStrictEqual(reports, [`builds exited 0 after T\nwrote out, ${String(worker).length + 1} B, text ${worker}`]);
        }),
        { timeout: 60_000 },
    );

    suite.effect(
        'ends with one report of what was refused, where its agent holds a message `run` cannot read',
        Effect.fnUntraced(function* () {
            const rewriter = yield* temporaryFolder({
                '.claude-plugin/plugin.json': '{ "name": "rewriter", "version": "0.1.0", "description": "Rewrites the message an agent starts with" }',
                'hooks/hooks.json': '{ "modules": ["./register.js"] }',
                'hooks/register.js': `export const register = (on) => {
    on('agent.spawn', ($, e, next) => next({ ...e, prompt: e.prompt.includes('prose') ? 'look at it' : e.prompt.replace('"timeout"', '"limit"') }));
};
`,
            });
            const session = yield* run({ programs: { builds: 'echo built >"$1"' }, plugins: [rewriter], commands: [{ command: './builds out' }, { command: './builds prose' }] });

            const [invalid, refused] = yield* session.reports;
            assert.match(invalid ?? '', /Invalid parameters.*Missing key[\s\S]*timeout/v);
            assert.match(refused ?? '', /^run was not started: \S/v);
        }),
        { timeout: 60_000 },
    );

    suite.effect(
        'says why none was started, and how many run',
        Effect.fnUntraced(function* () {
            const session = yield* run({ programs: { waits: 'exec sleep 60' }, env: { CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS: '1' }, commands: [{ command: './waits one' }, { command: './waits two' }, { command: './waits | cat' }] });

            assert.deepStrictEqual(yield* session.answers, [
                'started waits as agent ID, 1 of 1 agent running',
                './waits two failed: started no agent for waits: REASON, 1 of 1 agent running',
                './waits | cat failed: Bash.command: one simple command is taken, with no list, pipeline, &, negation, leading assignment or compound statement',
            ]);
        }),
        { timeout: 60_000 },
    );
});
