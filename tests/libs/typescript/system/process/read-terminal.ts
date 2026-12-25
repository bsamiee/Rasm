import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { ProcessInheritance } from '@rasm/process/inheritance';
import { runProcess } from '@rasm/process/run';
import { Console, Effect, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const READ = ['/bin/sh', '-c', 'read -r line </dev/tty; echo "read $line"'] as const;

runMain(
    Effect.gen(function* () {
        const { text } = yield* runProcess(READ, { stdin: 'inherit' });
        yield* Console.log(`run ${text}`);
        const { stdout } = yield* ChildProcess.make(READ[0], READ.slice(1), { stdin: 'inherit' }).pipe(Effect.provide(ProcessInheritance.layer()));
        yield* Console.log(`yielded ${yield* stdout.pipe(Stream.decodeText, Stream.mkString)}`);
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
