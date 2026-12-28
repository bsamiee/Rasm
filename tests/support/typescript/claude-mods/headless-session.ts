import process from 'node:process';
import { type Cause, Context, Effect, Fiber, FileSystem, Path, Pull, Queue, Schema, Semaphore, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

class HeadlessSession extends Context.Service<HeadlessSession>()('@rasm/testing-claude-mods/headless-session/HeadlessSession', {
    make: Effect.fnUntraced(function* ({ plugins, home, env, flags = [] }: { readonly plugins: readonly string[]; readonly home?: string; readonly env?: Readonly<Record<string, string>>; readonly flags?: readonly string[] }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        yield* Effect.forEach(plugins, (plugin) => fs.access(path.join(plugin, '.claude-plugin', 'plugin.json')), { discard: true });
        const folder = home ?? (yield* fs.makeTempDirectoryScoped());
        const [prompts, turn] = yield* Effect.all([Queue.unbounded<string, Cause.Done>(), Semaphore.make(1)]);
        const child = yield* ChildProcess.make('claude', ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', ...plugins.flatMap((plugin) => ['--plugin-dir', plugin]), '--strict-mcp-config', '--setting-sources', '', ...flags], {
            cwd: folder,
            env: { PATH: process.env['PATH'], HOME: folder, SHELL: '/bin/sh', CLAUDE_CONFIG_DIR: path.join(folder, 'config'), CLAUDE_CODE_STARTUP_FAILURE_RESULTS: '1', ANTHROPIC_API_KEY: 'none', ANTHROPIC_BASE_URL: 'http://127.0.0.1:9', ...env },
            extendEnv: false,
            forceKillAfter: '5 seconds',
            stdin: Stream.fromQueue(prompts).pipe(
                Stream.map((content) => `${encodePrompt({ type: 'user', message: { role: 'user', content } })}\n`),
                Stream.encodeText,
            ),
        });
        const diagnostics = yield* child.stderr.pipe(Stream.decodeText, Stream.mkString, Effect.forkScoped);
        const replies = yield* child.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.filterMap(decodeReply), Stream.toQueue({ capacity: 'unbounded' }));
        const end = Queue.end(prompts);
        const ended = end.pipe(
            Effect.andThen(Effect.all([child.exitStatus, Fiber.join(diagnostics)])),
            Effect.flatMap(([status, message]) => Effect.die(new Error(`claude ${status._tag} ${'code' in status ? status.code : status.signal}\n${message}`.trimEnd()))),
        );
        const reply = Queue.take(replies).pipe(
            Effect.flatMap(({ subtype, is_error, result, errors = [] }) => (is_error || result === undefined ? Effect.die(new Error([subtype, ...errors, result].join('\n').trimEnd())) : Effect.succeed(result))),
            Pull.catchDone(() => ended),
        );
        return {
            folder,
            pid: child.pid,
            prompt: (text: string) =>
                Queue.offer(prompts, text).pipe(
                    Effect.flatMap((sent) => (sent ? reply : ended)),
                    Semaphore.withPermit(turn),
                ),
            end,
            exitStatus: child.exitStatus,
        };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePrompt = Schema.encodeSync(Schema.fromJsonString(Schema.Struct({ type: Schema.tag('user'), message: Schema.Struct({ role: Schema.tag('user'), content: Schema.String }) })));
const decodeReply = Schema.decodeResult(Schema.fromJsonString(Schema.Struct({ type: Schema.Literal('result'), subtype: Schema.String, is_error: Schema.Boolean, result: Schema.optionalKey(Schema.String), errors: Schema.optionalKey(Schema.Array(Schema.String)) })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeadlessSession };
