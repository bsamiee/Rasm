import { basename, dirname, relative, resolve } from 'node:path';
import process from 'node:process';
import { cloneFile } from '@rasm/files/clone-file';
import { NxError } from '@rasm/nx/errors';
import { NxRuntime } from '@rasm/nx/runtime';
import { Clock, Console, Effect, FileSystem, Record } from 'effect';
import { MetalCompiler } from '#/metal/compiler';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makePath = (path: string) => path.replaceAll(/[ #$:\\]/gv, (character) => (character === '$' ? '$$' : `\\${character}`));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const linking = process.argv[2] === '--link';
const [toolchain = '', root = '', ...rest] = process.argv.slice(linking ? 3 : 2);
const [textures = '', unit = '', output = '', ...words] = linking ? ['', '', ...rest] : rest;

process.exitCode = await NxRuntime(
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const { compile, link } = yield* MetalCompiler(root, toolchain);
        const separator = words.indexOf('--');
        const { at, files, text, failed } = yield* linking ? link(words.slice(separator + 1), separator === -1 ? [] : words.slice(0, separator)) : compile(relative(root, unit), words, textures === '' ? undefined : textures);

        const place = Effect.gen(function* () {
            const directory = dirname(output);
            yield* fs.makeDirectory(directory, { recursive: true });
            const staged = resolve(yield* fs.makeTempDirectoryScoped({ directory }), basename(output));
            yield* cloneFile(at, staged).pipe(Effect.mapError((cause) => NxError.of({ _tag: 'Refused' }, output, cause)));
            const now = (yield* Clock.currentTimeMillis) / 1000;
            yield* fs.utimes(staged, now, now);
            const read = Record.keys(files).map((file) => makePath(resolve(root, file)));
            yield* linking ? Effect.void : fs.writeFileString(`${output}.d`, `${makePath(output)}: ${read.join(' ')}\n`);
            yield* fs.rename(staged, output);
        });

        yield* text === '' ? Effect.void : Console.error(text);
        yield* failed ? Effect.void : place;
        return failed ? 1 : 0;
    }),
);
