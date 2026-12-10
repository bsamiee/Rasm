import { Buffer } from 'node:buffer';
import { dirname, resolve } from 'node:path';
import process, { env } from 'node:process';
import { deserialize, serialize } from 'node:v8';
import { Suite } from '@rasm/nx/benchmark/suite';
import { Effect, type Record, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    config: Schema.String.annotate({ description: 'Vitest configuration relative to the workspace root, its folder the working directory' }),
    projects: Schema.Array(Schema.String).annotate({ description: 'Names of Vitest projects to run' }),
    attachmentsDir: Schema.optionalKey(Schema.String).annotate({ description: 'Folder of test attachments, relative to the workspace root' }),
    benchmark: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Runs matching benchmark files instead of test files' }),
});

class Request extends Schema.Opaque<Request>()(
    Schema.Struct({
        root: Schema.String,
        words: Schema.Array(Schema.String),
        maxWorkers: Schema.optionalKey(Schema.Int),
        benchmarkArtifacts: Schema.optionalKey(Schema.Boolean),
        fullBenchmark: Schema.optionalKey(Schema.Boolean),
        group: Schema.NonEmptyArray(Schema.Struct({ id: Schema.String, options: Schema.toType(Options) })),
    }),
) {
    static readonly Options = Options;
    static readonly Outcome = Schema.Union([
        Schema.Struct({
            ok: Schema.Literal(true),
            results: Schema.Array(
                Schema.Struct({
                    task: Schema.String,
                    result: Schema.Struct({
                        success: Schema.Boolean,
                        terminalOutput: Schema.String,
                        startTime: Schema.optionalKey(Schema.Finite),
                        endTime: Schema.optionalKey(Schema.Finite),
                        benchmarks: Schema.optionalKey(Suite.fields.benchmarks),
                        host: Suite.fields.host,
                    }),
                }),
            ),
        }),
        Schema.Struct({ ok: Schema.Literal(false), error: Schema.String }),
    ]);

    static readonly fork = Effect.fnUntraced(function* (request: Request, environment?: Record.ReadonlyRecord<string, string>) {
        const encoded = yield* Schema.encodeEffect(Request)(request);
        const runner = resolve(import.meta.dirname, import.meta.filename.endsWith('.ts') ? 'runner.ts' : 'runner.js');
        return yield* ChildProcess.make(process.execPath, [runner], {
            cwd: dirname(resolve(request.root, request.group[0].options.config)),
            env: { ...env, NODE_ENV: env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true', ...environment },
            detached: false,
            stdin: Stream.succeed(serialize(encoded)),
            stdout: 'inherit',
            stderr: 'inherit',
            additionalFds: { fd3: { type: 'output' } },
        }).pipe(
            Effect.map((handle) => handle.getOutputFd(3)),
            Stream.unwrap,
            Stream.runCollect,
            Effect.map((chunks): unknown => deserialize(Buffer.concat(chunks))),
            Effect.flatMap(Schema.decodeUnknownEffect(Request.Outcome)),
        );
    }, Effect.scoped);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Request };
