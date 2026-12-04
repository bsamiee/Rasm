import { homedir } from 'node:os';
import { join } from 'node:path';
import { install } from '@rasm/nx/install';
import { executor, spawn } from '@rasm/nx/runtime';
import { Console, Effect, Schema } from 'effect';
import { execute as run } from '#/executors/run/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        run: Schema.NonEmptyArray(Schema.String).annotate({ description: 'swift build invocation writing the product' }),
        sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without its --sign <identity> and file' }),
        product: Schema.String.annotate({ description: 'Executable product to install' }),
    }).annotate({ description: 'Builds a SwiftPM executable product, signs it under the Apple Development identity, and swaps it over ~/.local/bin/<product>, running processes keeping the image they started from' }),
    function* ({ run: build, sign, product, __unparsed__: words }, context) {
        const at = join(homedir(), '.local', 'bin', product);
        yield* Effect.promise(() => run({ runs: [build], __unparsed__: words }, context));
        const bin = yield* spawn([...build, ...words, '--show-bin-path'], { cwd: context.root });
        yield* install([[join(bin.trim(), product), at]], (staged) => spawn([...sign, '--sign', 'Apple Development', staged], { cwd: context.root }));
        yield* Console.log(`installed: ${at}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
