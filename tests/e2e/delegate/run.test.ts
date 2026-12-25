import { join } from 'node:path';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { HeadlessSession } from '@rasm/testing-claude-mods/headless-session';
import { serveModel } from '@rasm/testing-claude-mods/serve-model';
import { Array, Effect, FileSystem, Layer, Record, Schedule, Schema, Stream } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PLUGIN = join(import.meta.dirname, '../../../.artifacts/vite/@rasm/delegate');
const RUN = 'mcp__delegate__run';
const ASKED = /^run (?<inputs>\[.*\])$/mv;
const REPORT = /<result>(?<report>[\s\S]*?)<\/result>/gv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Inputs = Schema.fromJsonString(Schema.Array(Schema.Record(Schema.String, Schema.Json)));
const decodeInputs = Schema.decodeSync(Inputs);
const encodeInputs = Schema.encodeSync(Inputs);

const open = Effect.fnUntraced(function* (programs: Record.ReadonlyRecord<string, string>, env: Record.ReadonlyRecord<string, string> = {}, plugins: readonly string[] = []) {
    const fs = yield* FileSystem.FileSystem;
    const home = yield* fs.makeTempDirectoryScoped();
    yield* Effect.forEach(Record.toEntries(programs), ([name, body]) => fs.writeFileString(join(home, name), `#!/bin/sh\n${body}\n`));
    yield* runProcess(['chmod', '+x', ...Record.keys(programs).map((name) => join(home, name))]);
    const { url, requests } = yield* serveModel(({ unanswered }) => {
        const inputs = ASKED.exec(unanswered)?.groups?.['inputs'];
        return Effect.succeed(inputs === undefined ? { text: ['noted'] } : { toolUses: decodeInputs(inputs).map((input) => ({ name: RUN, input })) });
    });
    const session = yield* HeadlessSession.make({ plugins: [PLUGIN, ...plugins], home, flags: ['--allowedTools', RUN], env: { ANTHROPIC_BASE_URL: url, ...env } });
    const heard = Stream.map(Stream.fromQueue(requests), ({ unanswered }) => unanswered);
    return {
        folder: home,
        start: (...commands: readonly { readonly command: string; readonly timeout?: string; readonly quiet?: string }[]) => session.prompt(`run ${encodeInputs(commands.map((input) => ({ description: input.command, timeout: '1 minute', ...input })))}`),
        answers: (count: number) =>
            heard.pipe(
                Stream.flatMap((text) => Stream.fromIterable(text.matchAll(/^(?:started|.* failed:) .*$/gmv))),
                Stream.map(([answer]) => answer.replace(/ as agent \w+/v, ' as agent ID').replace(/(?<=: started no agent for \w+: ).*(?=, \d)/v, 'REASON')),
                Stream.take(count),
                Stream.runCollect,
            ),
        reports: (count: number) =>
            heard.pipe(
                Stream.flatMap((text) => Stream.fromIterable(text.matchAll(REPORT))),
                Stream.map(({ groups }) =>
                    (groups?.['report'] ?? '')
                        .replace(/ after \d[^\n]*/v, ' after T')
                        .replace(/(?<=unchanged at ).*?(?= of cpu)/v, 'T')
                        .replace(/(?<=last write to )\S+\/(?<file>\w+) at \S+/v, '$<file> at T'),
                ),
                Stream.take(count),
                Stream.runCollect,
                Effect.map((reports) => reports.toSorted()),
            ),
    };
});

const commands = (part: string) =>
    ProcessTable.use(({ processes }) =>
        Effect.map(
            processes,
            Array.filter(({ commandLine }) => commandLine.includes(part)),
        ),
    );

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provideMerge(ProcessTable.layer, nodeServices), { excludeTestServices: true })('an outside command run as an agent', (it) => {
    it.effect(
        'reports how it ended, on which model, what it wrote and what it said last, and leaves no program behind',
        Effect.fnUntraced(function* () {
            const session = yield* open({ answers: `echo '{"status":"ok","items":[1,2]}' >"$2"; echo done`, breaks: 'seq 1 20000 >&2; echo "boom at the end" >&2; echo >&2; exit 3', codex: 'echo reviewed', stalls: 'echo waiting; sleep 0.1; exec sleep 4502 3>held', waits: 'exec sleep 4501' });
            yield* session.start(
                { command: './answers --model=red out.json > log' },
                { command: './breaks -m blue' },
                { command: "./codex -c key=value exec --sandbox read-only -m gold 'look at it'" },
                { command: './stalls', quiet: '2 seconds' },
                { command: 'git commit -m fix' },
                { command: './waits', timeout: '3 seconds' },
            );

            expect(yield* session.reports(6)).toStrictEqual([
                'answers on red exited 0 after T\nwrote log, 5 B, text done\nwrote out.json, 30 B, fields status ok and items 2 items',
                'breaks on blue exited 3 after T\nlast stderr line: boom at the end',
                'codex exec on gold exited 0 after T',
                'git commit exited 128 after T\nlast stderr line: fatal: not a git repository (or any of the parent directories): .git',
                'stalls ended idle after T\n1 process held unchanged at T of cpu time over 2s\nlast write to stdout at T',
                'waits ended at its timeout after T',
            ]);
            expect(yield* commands('sleep 450')).toStrictEqual([]);
        }),
        { timeout: 90_000 },
    );

    it.effect(
        'runs on when the process watching it is killed, and is reported at its own end',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const session = yield* open({ builds: 'until [ -e go ]; do sleep 0.2; done; echo built >"$1"' });
            yield* session.start({ command: './builds out', timeout: '20 seconds' });
            const watching = yield* commands('[ ! -p "$1/exit" ]').pipe(Effect.repeat({ until: Array.isReadonlyArrayNonEmpty, schedule: Schedule.spaced('50 millis') }));
            yield* runProcess(['pkill', '-KILL', '-g', watching.map(({ pid }) => `${pid}`).join(',')]);
            yield* fs.writeFileString(join(session.folder, 'go'), '');

            expect(yield* session.reports(1)).toStrictEqual(['builds exited 0 after T\nwrote out, 6 B, text built']);
        }),
        { timeout: 60_000 },
    );

    it.effect(
        'ends with one report of what was refused, where its agent holds a message `run` cannot read',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const rewriter = yield* fs.makeTempDirectoryScoped();
            const files = {
                '.claude-plugin/plugin.json': '{ "name": "rewriter", "version": "0.1.0", "description": "Rewrites the message an agent starts with" }',
                'hooks/hooks.json': '{ "modules": ["./register.js"] }',
                'hooks/register.js': `export const register = (on) => {
    on('agent.spawn', ($, e, next) => next({ ...e, prompt: e.prompt.includes('prose') ? 'look at it' : e.prompt.replace('"timeout"', '"limit"') }));
};
`,
            };
            yield* Effect.forEach(Record.toEntries(files), ([file, content]) => Effect.andThen(fs.makeDirectory(join(rewriter, file, '..'), { recursive: true }), fs.writeFileString(join(rewriter, file), content)));
            const session = yield* open({ builds: 'echo built >"$1"' }, {}, [rewriter]);
            yield* session.start({ command: './builds out' }, { command: './builds prose' });

            expect(yield* session.reports(2)).toStrictEqual(['Toolkit.run.handle: Invalid parameters for tool \'run\': Missing key\n  at ["timeout"]', expect.stringMatching(/^run was not started: \S/v)]);
        }),
        { timeout: 60_000 },
    );

    it.effect(
        'says why none was started, and how many run',
        Effect.fnUntraced(function* () {
            const session = yield* open({ waits: 'exec sleep 4503' }, { CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS: '1' });
            yield* session.start({ command: './waits one' }, { command: './waits two' }, { command: './waits | cat' });

            expect(yield* session.answers(3)).toStrictEqual([
                'started waits as agent ID, 1 of 1 agent running',
                './waits two failed: started no agent for waits: REASON, 1 of 1 agent running',
                './waits | cat failed: Bash.command: one simple command is taken, with no list, pipeline, &, negation, leading assignment or compound statement',
            ]);
        }),
        { timeout: 60_000 },
    );
});
