import { constants, copyFileSync } from 'node:fs';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import { NxRuntime } from '@rasm/nx/runtime';
import { Clock, Console, Effect, FileSystem, Function, Record } from 'effect';
import { MetalCompiler } from '#/compiler';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const STRIP = '-strip-debug';
const argv = process.argv.slice(2);

process.exitCode = await NxRuntime(
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const stamp = (target: string) => Effect.flatMap(Clock.currentTimeMillis, (now) => fs.utimes(target, now / 1000, now / 1000));
        const materialize = Effect.fnUntraced(function* (source: string, target: string) {
            const staged = `${target}.${process.pid}.${String(yield* Clock.currentTimeNanos)}.tmp`;
            yield* fs.makeDirectory(dirname(target), { recursive: true });
            yield* Effect.gen(function* () {
                yield* Effect.try({ try: () => copyFileSync(source, staged, constants.COPYFILE_FICLONE), catch: Function.constUndefined }).pipe(Effect.catch(() => fs.copyFile(source, staged)));
                yield* stamp(staged);
                yield* fs.rename(staged, target);
            }).pipe(Effect.onError(() => Effect.ignore(fs.remove(staged, { force: true }))));
        });
        const runLink = Effect.fnUntraced(function* (args: readonly string[]) {
            const [toolchain = '', root = '', output = '', ...rest] = args;
            const separator = rest.indexOf('--');
            const flags = separator === -1 ? [] : rest.slice(0, separator);
            const inputs = separator === -1 ? rest : rest.slice(separator + 1);
            const { link } = yield* MetalCompiler(root, toolchain);
            const { at, text, failed } = yield* link(inputs, flags);
            yield* text === '' ? Effect.void : Console.error(text);
            yield* failed ? Effect.void : materialize(at, output);
            return failed ? 1 : 0;
        });
        const runCompile = Effect.fnUntraced(function* (args: readonly string[]) {
            const [toolchain = '', root = '', unit = '', output = '', ...words] = args;
            const { compile, xcrun } = yield* MetalCompiler(root, toolchain);
            const { at, files, text, failed } = yield* compile(
                relative(root, unit),
                words.filter((word) => word !== STRIP),
            );
            const read = Record.keys(files).map((file) => join(root, file).replaceAll(' ', String.raw`\ `));
            const place = Effect.gen(function* () {
                yield* words.includes(STRIP) ? Effect.andThen(xcrun(['metal-opt', STRIP, at, '-o', output]), stamp(output)) : materialize(at, output);
                yield* fs.writeFileString(`${output}.d`, `${output.replaceAll(' ', String.raw`\ `)}: ${read.join(' ')}\n`);
            });
            yield* text === '' ? Effect.void : Console.error(text);
            yield* failed ? Effect.void : place;
            return failed ? 1 : 0;
        });
        return yield* argv[0] === '--link' ? runLink(argv.slice(1)) : runCompile(argv);
    }),
);
