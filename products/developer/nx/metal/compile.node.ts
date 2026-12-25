import { join, relative } from 'node:path';
import process from 'node:process';
import { NxRuntime } from '@rasm/nx/runtime';
import { Clock, Console, Effect, FileSystem, Record } from 'effect';
import { MetalCompiler } from '#/compiler';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const STRIP = '-strip-debug';
const [toolchain = '', root = '', unit = '', output = '', ...words] = process.argv.slice(2);

process.exitCode = await NxRuntime(
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const { compile, xcrun } = yield* MetalCompiler(root, toolchain);
        const { at, files, text, failed } = yield* compile(
            relative(root, unit),
            words.filter((word) => word !== STRIP),
        );
        const read = Record.keys(files).map((file) => join(root, file).replaceAll(' ', String.raw`\ `));
        const place = Effect.gen(function* () {
            yield* words.includes(STRIP) ? xcrun(['metal-opt', STRIP, at, '-o', output]) : fs.copyFile(at, output);
            const now = (yield* Clock.currentTimeMillis) / 1000;
            yield* fs.utimes(output, now, now);
            yield* fs.writeFileString(`${output}.d`, `${output.replaceAll(' ', String.raw`\ `)}: ${read.join(' ')}\n`);
        });
        yield* text === '' ? Effect.void : Console.error(text);
        yield* failed ? Effect.void : place;
        return failed ? 1 : 0;
    }),
);
