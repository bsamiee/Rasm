import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { Console, Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(
    runProcess(['/bin/sh', '-c', 'read -r line </dev/tty; echo "read $line"'], { stdin: 'inherit' }).pipe(
        Effect.flatMap(({ text }) => Console.log(text)),
        Effect.provide(layer),
    ),
);
