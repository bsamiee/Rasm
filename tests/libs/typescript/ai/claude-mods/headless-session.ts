import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { type Cause, Context, Effect, FileSystem, Layer, Queue, Schema, Semaphore, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import { inject } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Prompt = Schema.fromJsonString(Schema.Struct({ type: Schema.tag('user'), message: Schema.Struct({ role: Schema.tag('user'), content: Schema.String }) }));
const Call = Schema.fromJsonString(Schema.Struct({ operation: Schema.String, args: Schema.Array(Schema.Json) }));
const Reply = Schema.fromJsonString(Schema.Struct({ type: Schema.Literal('result'), result: Schema.String }));
const Outcome = Schema.fromJsonString(Schema.Struct({ value: Schema.optionalKey(Schema.Json), failure: Schema.optionalKey(Schema.Json) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePrompt = Schema.encodeSync(Prompt);
const encodeCall = Schema.encodeEffect(Call);
const decodeReply = Schema.decodeResult(Reply);
const decodeOutcome = Schema.decodeEffect(Outcome);

class HeadlessSession extends Context.Service<HeadlessSession>()('@rasm/test-claude-mods/headless-session/HeadlessSession', {
    make: Effect.fnUntraced(function* ({ plugin, home, env }: { readonly plugin: 'sample-plugin' | 'shell-plugin'; readonly home?: string; readonly env?: Readonly<Record<string, string>> }) {
        const fs = yield* FileSystem.FileSystem;
        const folder = home ?? (yield* fs.makeTempDirectoryScoped());
        const [prompts, turn] = yield* Effect.all([Queue.unbounded<string, Cause.Done>(), Semaphore.make(1)]);
        const child = yield* ChildProcess.make('claude', ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', '--plugin-dir', join(inject('plugins'), plugin), '--strict-mcp-config', '--setting-sources', ''], {
            cwd: folder,
            env: { PATH: process.env['PATH'], HOME: folder, SHELL: '/bin/sh', CLAUDE_CONFIG_DIR: join(folder, 'config'), ANTHROPIC_API_KEY: 'none', ANTHROPIC_BASE_URL: 'http://127.0.0.1:9', ...env },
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
            evaluate: (operation: string, ...args: readonly Schema.Json[]) =>
                encodeCall({ operation, args }).pipe(
                    Effect.flatMap((call) => Queue.offer(prompts, `/evaluate ${call}`)),
                    Effect.andThen(Queue.take(replies)),
                    Effect.catchTag('Done', () => ended),
                    Effect.flatMap(({ result }) => decodeOutcome(result.slice(result.indexOf('{')))),
                    Semaphore.withPermit(turn),
                ),
            end: Queue.end(prompts),
            exitStatus: child.exitStatus,
        };
    }),
}) {
    static readonly layer = (options: { readonly plugin: 'sample-plugin' | 'shell-plugin'; readonly env?: Readonly<Record<string, string>> }) => Layer.effect(this, this.make(options)).pipe(Layer.provideMerge(layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeadlessSession };
