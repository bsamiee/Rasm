import { homedir } from 'node:os';
import { join } from 'node:path';
import { install } from '@rasm/nx/install';
import { executor, spawn, UnparsedArguments } from '@rasm/nx/runtime';
import { Console, Effect, Schema } from 'effect';
import { execute as run } from '#/executors/run/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        run: Schema.NonEmptyArray(Schema.String).annotate({ description: 'The swift build invocation that writes the product' }),
        sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'The codesign invocation that takes --sign <identity> and the signed file' }),
        product: Schema.String.annotate({ description: 'Executable product the plugin infers from swift package describe' }),
        __unparsed__: UnparsedArguments,
    }).annotate({
        title: 'Install',
        description:
            "Builds a SwiftPM executable product in release, signs a copy staged beside ~/.local/bin/<product>, the per-user folder launchd's PATH holds, under the Apple Development identity with the hardened runtime, and exchanges it with the executable installed there by one rename, or two where the volume exchanges none",
    }),
    function* ({ run: build, sign, product, __unparsed__: words }, context) {
        const at = join(homedir(), '.local', 'bin', product);
        yield* Effect.promise(() => run({ runs: [build], __unparsed__: words }, context));
        const bin = yield* spawn([...build, ...words, '--show-bin-path'], { cwd: context.root });
        yield* install([[join(bin.trim(), product), at]], (staged) => spawn([...sign, '--sign', 'Apple Development', staged], { cwd: context.root }));
        yield* Console.log(`Replaced ${at} by rename, so a running process keeps the image it started from`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
