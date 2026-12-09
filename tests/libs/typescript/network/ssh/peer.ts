import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { Forward } from '@rasm/ssh/forward';
import { Array, Console, Effect, Layer, Option, Schema, Stdio } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const PeerRequest = Object.assign(Schema.fromJsonString(Schema.Struct({ folder: Schema.String, host: Destination, forward: Schema.OptionFromOptionalKey(Forward), calls: Schema.Int, remote: Schema.NonEmptyArray(Schema.String) })), {
    response: Schema.String.pipe(Schema.Array, Schema.fromJsonString),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const program = Effect.gen(function* () {
    const args = yield* Effect.flatMap(Stdio.Stdio, (stdio) => stdio.args);
    const { folder, host, forward, calls, remote } = yield* Array.last(args).pipe(Effect.fromOption, Effect.flatMap(Schema.decodeEffect(PeerRequest)));
    const ssh = yield* SshClient.make(folder);
    yield* Option.map(forward, (spec) => ssh.forward(host, spec)).pipe(Effect.transposeOption);
    const results = yield* Effect.forEach(Array.range(1, calls), () => ssh.run(host, remote), { concurrency: 'unbounded' });
    return yield* Effect.flatMap(Schema.encodeEffect(PeerRequest.response)(results), Console.log);
});

if (import.meta.main) {
    runMain(program.pipe(Layer.effectDiscard, Layer.launch, Effect.provide(layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PeerRequest };
