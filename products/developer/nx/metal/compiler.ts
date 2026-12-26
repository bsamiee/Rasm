import { realpathSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { ContentStore } from '@rasm/nx-cpp/content-store';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Clock, Effect, FileSystem, Option, Result, String } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SEARCH = /^-(?:F|I|isystem)/v;
const TEXTURES = join(dirname(findPackageJSON(import.meta.url) ?? ''), 'textures');
const VALIDATED = '-fmodules-validate-input-files-content';
const ANALYSIS = ['--analyze', '--analyzer-output', 'text', '-D__metal_clamp(value,least,most,...)=__metal_##__VA_OPT__(f)##min(__metal_##__VA_OPT__(f)##max(value,least __VA_OPT__(,) __VA_ARGS__),most __VA_OPT__(,) __VA_ARGS__)'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (root: string, path: string) => [relative(realpathSync(root), realpathSync(resolve(root, path))), relative(root, resolve(root, path))].find(NxWorkspace.isContained) ?? '';
const dependencies = (root: string, rule: string) =>
    Array.dedupe(
        rule
            .replaceAll('\\\n', '')
            .trim()
            .split(/(?<!\\) +/v)
            .slice(1)
            .map((path) => located(root, path.replaceAll(/\\(?=.)/gv, '')))
            .filter(String.isNonEmpty),
    );

const MetalCompiler = Effect.fnUntraced(function* (root: string, stated?: string) {
    const fs = yield* FileSystem.FileSystem;
    const { seat, remember } = yield* ContentStore(root);
    const prefixes = Array.dedupe([`${realpathSync(root)}/`, `${root}/`]).toSorted((left, right) => right.length - left.length);
    const normalize = (word: string) => prefixes.reduce((held, prefix) => held.replaceAll(prefix, ''), word).replace(/(?<=.)\/$/v, '');
    const xcrun = (words: Array.NonEmptyReadonlyArray<string>, options?: Parameters<typeof runProcess<never, never>>[1]) => runProcess(['nice', 'xcrun', '--sdk', 'macosx', ...words], { cwd: root, accepts: ({ status }) => status._tag === 'Exited', ...options });
    const queried = Effect.map(
        Effect.forEach([['--show-sdk-build-version'], ['metal', '--version']] as const, (words) => xcrun(words)),
        (ended) => ended.map(({ stdout }) => stdout.split('\n', 1).join('')).join(' '),
    );
    const toolchain = stated ?? (yield* queried);
    const invoke = Effect.fnUntraced(function* (words: readonly string[], output: string) {
        const [started, ended] = yield* seat(Effect.all([Clock.currentTimeMillis, xcrun(['metal', ...words, '-MMD', '-MF', `${output}.d`, '-o', output])]));
        const rule = yield* NxWorkspace.readOptional(`${output}.d`);
        return { started, text: ended.stderr, failed: !ended.hasExitCode(0), files: Option.map(rule, (listed) => dependencies(root, listed)) };
    });
    const headers = Array.map(['module.modulemap', 'textures.h'], (name) => hashFile(join(TEXTURES, name)));
    const textures = Effect.fnUntraced(function* (options: readonly string[]) {
        const copied = yield* remember(hashObject(headers), (output) => Effect.as(fs.copy(TEXTURES, output), { started: 0, text: '', failed: false, files: Option.some([]) }));
        return yield* remember(hashObject([toolchain, headers, options.toSorted()]), (output) => invoke([...options, VALIDATED, '-Xclang', '-emit-module', '-Xclang', '-fmodule-name=textures', '-x', 'metal', '-c', join(copied.at, 'module.modulemap')], output)).pipe(
            Effect.map(({ at, failed }) => (failed ? [] : [VALIDATED, '-Xclang', `-fmodule-file=${at}`])),
        );
    });
    const compiling = (mode: readonly string[], modules: (options: readonly string[]) => Effect.Effect<readonly string[], Effect.Error<ReturnType<typeof textures>>, Effect.Services<ReturnType<typeof textures>>>) =>
        Effect.fnUntraced(function* (unit: string, words: readonly string[]) {
            const [searched, options] = Array.partition(words.map(normalize), (word) => (SEARCH.test(word) ? Result.succeed(word) : Result.fail(word)));
            const search = Array.dedupe(searched);
            const source = unit.endsWith('.metal') ? [unit] : ['-include', unit, '-x', 'metal', '/dev/null'];
            return yield* remember(hashObject([toolchain, mode, options.toSorted(), search, unit]), (output) =>
                Effect.flatMap(modules(options), (loaded) => invoke([...options, ...search, ...loaded, ...mode, ...source], output)).pipe(Effect.map((made) => ({ ...made, files: Option.filter(made.files, (files) => files.includes(located(root, unit))) }))),
            );
        });
    const link = Effect.fnUntraced(function* (inputs: readonly string[], words: readonly string[]) {
        const flags = words.filter(String.isNonEmpty).toSorted();
        const digests = inputs.map(hashFile);
        return yield* remember(hashObject([toolchain, 'link', flags, digests]), (output) =>
            seat(Effect.all([Clock.currentTimeMillis, xcrun(['metal', ...flags, ...inputs, '-o', output])])).pipe(
                Effect.map(([started, ended]) => ({ started, text: ended.stderr, failed: !ended.hasExitCode(0), files: ended.hasExitCode(0) && inputs.every((file, index) => digests[index] !== null && hashFile(file) === digests[index]) ? Option.some([]) : Option.none() })),
            ),
        );
    });
    return { xcrun, seat, remember, link, compile: compiling(['-fno-finite-loops', '-gline-tables-only', '-frecord-sources', '-c'], textures), analyze: compiling(ANALYSIS, () => Effect.succeed([])) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MetalCompiler };
