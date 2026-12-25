import process from 'node:process';
import { type Cause, Context, Effect, FileSystem, Path, Queue, Schema, Semaphore, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

const Prompt = Schema.fromJsonString(Schema.Struct({ type: Schema.tag('user'), message: Schema.Struct({ role: Schema.tag('user'), content: Schema.String }) }));
const Reply = Schema.fromJsonString(Schema.Struct({ type: Schema.Literal('result'), result: Schema.String }));

class HeadlessSession extends Context.Service<HeadlessSession>()('@rasm/testing-claude-mods/headless-session/HeadlessSession', {
    make: Effect.fnUntraced(function* ({ plugins, home, env, flags = [] }: { readonly plugins: readonly string[]; readonly home?: string; readonly env?: Readonly<Record<string, string>>; readonly flags?: readonly string[] }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        yield* Effect.forEach(plugins, (plugin) => fs.access(path.join(plugin, '.claude-plugin', 'plugin.json')), { discard: true });
        const folder = home ?? (yield* fs.makeTempDirectoryScoped());
        const [prompts, turn] = yield* Effect.all([Queue.unbounded<string, Cause.Done>(), Semaphore.make(1)]);
        const child = yield* ChildProcess.make('claude', ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', ...plugins.flatMap((plugin) => ['--plugin-dir', plugin]), '--strict-mcp-config', '--setting-sources', '', ...flags], {
            cwd: folder,
            env: { PATH: process.env['PATH'], HOME: folder, SHELL: '/bin/sh', CLAUDE_CONFIG_DIR: path.join(folder, 'config'), ANTHROPIC_API_KEY: 'none', ANTHROPIC_BASE_URL: 'http://127.0.0.1:9', ...env },
            extendEnv: false,
            stdin: Stream.fromQueue(prompts).pipe(
                Stream.map((content) => `${encodePrompt({ type: 'user', message: { role: 'user', content } })}\n`),
                Stream.encodeText,
            ),
        });
        const replies = yield* child.stdout.pipe(
            Stream.decodeText,
            Stream.splitLines,
            Stream.filterMap((line) => decodeReply(line)),
            Stream.toQueue({ capacity: 'unbounded' }),
        );
        const ended = child.stderr.pipe(
            Stream.decodeText,
            Stream.mkString,
            Effect.flatMap((text) => Effect.die(new Error(`claude ended: ${text}`))),
        );
        return {
            folder,
            pid: child.pid,
            prompt: (text: string) =>
                Queue.offer(prompts, text).pipe(
                    Effect.andThen(Queue.take(replies)),
                    Effect.map(({ result }) => result),
                    Effect.catchTag('Done', () => ended),
                    Semaphore.withPermit(turn),
                ),
            end: Queue.end(prompts),
            exitStatus: child.exitStatus,
        };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePrompt = Schema.encodeSync(Prompt);
const decodeReply = Schema.decodeResult(Reply);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeadlessSession };
