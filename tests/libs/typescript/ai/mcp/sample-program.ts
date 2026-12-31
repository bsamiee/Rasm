import process from 'node:process';
import { Cli } from '@rasm/mcp/cli.node';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { main } from '@rasm/process/main.node';
import { runProcess } from '@rasm/process/run';
import { Cause, Config, Context, Deferred, Effect, Layer, Schema, Stream, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { ChildProcessSpawner } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const Count = Context.Reference<number>('test/mcp/program/count', { defaultValue: () => 0 });

// --- [TYPES] ---------------------------------------------------------------------------

class Quit extends Context.Service<Quit, Deferred.Deferred<void>>()('@rasm/test-mcp/sample-program/Quit') {}

const Tools = Toolkit.make(
    Tool.make('set_count', { parameters: Schema.Struct({ count: Schema.Int }), success: Schema.Int, dependencies: [Handle] }),
    Tool.make('get_count', { success: Schema.Int, dependencies: [Handle] }),
    Tool.make('work', { description: 'Runs until the server ends, answering at once', success: Schema.String }),
    Tool.make('hold', { description: 'Reports progress once, then runs until the server ends', success: Schema.String }),
    Tool.make('child_folders', { description: 'Folders a child process reads from its environment', success: Schema.String, failure: Schema.ErrorInstance() }),
    Tool.make('quit', { success: Schema.String }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const tools = Server.toolkit(Tools).pipe(
    Layer.provide(
        Tools.toLayer(
            Effect.gen(function* () {
                const [spawner, quit] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, Quit]);
                return {
                    set_count: ({ count }) => Handle.use(({ set }) => set(Count, count)).pipe(Effect.as(count)),
                    get_count: () => Handle.use(({ get }) => get(Count)),
                    work: () => ToolCall.use(({ returnEarly }) => returnEarly(Stream.succeed('started'))).pipe(Effect.andThen(Effect.never)),
                    hold: () => ToolCall.use(({ progress }) => progress({ progress: 1 })).pipe(Effect.andThen(Effect.never)),
                    child_folders: () => runProcess([process.execPath, '-p', '[process.env.SAMPLE_OUTPUT_DIR, process.env.SAMPLE_STATE_DIR].join(" ")'], { stderr: 'inherit' }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.map(Struct.get('text'))),
                    quit: () => Effect.as(Deferred.succeed(quit, undefined), 'ending'),
                };
            }),
        ),
    ),
    Layer.merge(Layer.effectDiscard(Server.use(({ persist }) => persist(Count, Schema.Int)))),
    Layer.merge(HttpRouter.add('GET', '/health', HttpServerResponse.text('up'))),
    Layer.provideMerge(Layer.effect(Quit, Deferred.make<void>())),
);

const registrations = Config.Boolean('broken').pipe(
    Config.withDefault(false),
    Effect.map((broken) => (broken ? Layer.effect(Quit, Effect.fail(new Cause.IllegalArgumentError('sample failed to open'))) : tools)),
    Layer.unwrap,
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

main()(Cli.serve({ identifier: 'test.sample', version: '1.2.3', description: 'Sample MCP program', registrations, ended: Effect.flatMap(Quit, Deferred.await) }));
