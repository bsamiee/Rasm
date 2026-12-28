import { inheritProcess } from '@rasm/process/inheritance';
import { main } from '@rasm/process/main.node';
import { runProcess } from '@rasm/process/run';
import { Console, Effect, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const read = ChildProcess.make('/bin/sh', ['-c', String.raw`IFS= read -r line </dev/tty && printf "read %s\n" "$line"`], { stdin: 'inherit' });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

main()(
    Effect.gen(function* () {
        const { text } = yield* runProcess(read);
        yield* Console.log(`run ${text}`);
        const { exitCode, stdout } = yield* Effect.provide(read, inheritProcess());
        const [code, output] = yield* Effect.all([exitCode, stdout.pipe(Stream.decodeText, Stream.mkString)], { concurrency: 'unbounded' });
        yield* Console.log(`yielded ${code} ${output.trimEnd()}`);
    }).pipe(Effect.scoped),
);
