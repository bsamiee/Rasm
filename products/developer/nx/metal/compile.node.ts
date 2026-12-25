import { join, relative } from 'node:path';
import process from 'node:process';
import { Runtime } from '@rasm/nx/runtime';
import { Clock, Console, Effect, FileSystem, Record } from 'effect';
import { MetalCompiler } from '#/compiler';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const [toolchain = '', root = '', unit = '', output = '', ...words] = process.argv.slice(2);

process.exitCode = await Runtime(
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const { compile } = yield* MetalCompiler(root, toolchain);
        const { at, files, text, failed } = yield* compile(relative(root, unit), words);
        const read = Record.keys(files).map((file) => join(root, file).replaceAll(' ', String.raw`\ `));
        const place = Effect.gen(function* () {
            yield* fs.copyFile(at, output);
            const now = (yield* Clock.currentTimeMillis) / 1000;
            yield* fs.utimes(output, now, now);
            yield* fs.writeFileString(`${output}.d`, `${output.replaceAll(' ', String.raw`\ `)}: ${read.join(' ')}\n`);
        });
        yield* text === '' ? Effect.void : Console.error(text);
        yield* failed ? Effect.void : place;
        return failed ? 1 : 0;
    }),
);
