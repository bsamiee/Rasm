import { Buffer } from 'node:buffer';
import { extname, resolve } from 'node:path';
import process, { env } from 'node:process';
import { deserialize, serialize } from 'node:v8';
import { Suite } from '@rasm/nx/benchmark/suite';
import { Cause, Effect, type Record, Schema, Stream } from 'effect';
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
        group: Schema.NonEmptyArray(Schema.Struct({ id: Schema.String, options: Options })),
    }),
) {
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
                        benchmarks: Suite.fields.benchmarks.value.pipe(Schema.Array, Schema.optionalKey),
                        host: Suite.fields.host,
                    }),
                }),
            ),
        }),
        Schema.Struct({ ok: Schema.Literal(false), error: Schema.String }),
    ]);

    static readonly fork = Effect.fnUntraced(function* (request: Request, environment?: Record.ReadonlyRecord<string, string>) {
        const encoded = yield* Schema.encodeEffect(Request)(request);
        return yield* ChildProcess.make(process.execPath, [resolve(import.meta.dirname, `runner${extname(import.meta.filename)}`)], {
            env: { ...env, ...environment },
            detached: false,
            stdin: Stream.succeed(serialize(encoded)),
            stdout: 'inherit',
            stderr: 'inherit',
            additionalFds: { fd3: { type: 'output' } },
        }).pipe(
            Effect.flatMap((handle) =>
                Effect.zipWith(
                    handle.getOutputFd(3).pipe(Stream.runCollect),
                    handle.exitStatus.pipe(
                        Effect.filterOrFail(
                            (status) => status._tag === 'Exited' && status.code === 0,
                            (status) => new Cause.UnknownError(status, 'Vitest runner did not exit successfully'),
                        ),
                    ),
                    (chunks) => chunks,
                    { concurrent: true },
                ),
            ),
            Effect.flatMap((chunks) =>
                Effect.try({
                    try: (): unknown => deserialize(Buffer.concat(chunks)),
                    catch: (cause) => new Cause.UnknownError(cause, 'Vitest runner did not return a readable result'),
                }),
            ),
            Effect.flatMap(Schema.decodeUnknownEffect(Request.Outcome)),
        );
    }, Effect.scoped);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Request };
