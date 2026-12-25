import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { Forward } from '@rasm/ssh/forward';
import { Array, Console, Effect, Layer, Option, Schema, Stdio } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const SecondClientRequest = Object.assign(Schema.fromJsonString(Schema.Struct({ folder: Schema.String, destination: Schema.toEncoded(Destination), forward: Schema.OptionFromOptionalKey(Forward), calls: Schema.Int, command: Schema.NonEmptyArray(Schema.String) })), {
    response: Schema.String.pipe(Schema.Array, Schema.fromJsonString),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const program = Effect.gen(function* () {
    const args = yield* Effect.flatMap(Stdio.Stdio, (stdio) => stdio.args);
    const { folder, destination, forward, calls, command } = yield* Array.last(args).pipe(Effect.fromOption, Effect.flatMap(Schema.decodeEffect(SecondClientRequest)));
    const ssh = yield* SshClient.make(folder);
    const connection = yield* ssh.connect(destination);
    yield* Option.map(forward, connection.forward).pipe(Effect.transposeOption);
    const results = yield* Effect.forEach(Array.range(1, calls), () => connection.run(command), { concurrency: 'unbounded' });
    return yield* Effect.flatMap(Schema.encodeEffect(SecondClientRequest.response)(results.map(({ stdout }) => stdout)), Console.log);
});

if (import.meta.main) {
    runMain(program.pipe(Layer.effectDiscard, Layer.launch, Effect.provide(layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SecondClientRequest };
