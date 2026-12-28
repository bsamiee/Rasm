import { findPackageJSON } from 'node:module';
import { dirname, extname, isAbsolute, join, relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { ContentStore } from '@rasm/nx-cpp/content-store';
import { Includes } from '@rasm/nx-cpp/includes';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Option, Predicate, String, Struct } from 'effect';
import { UserDirectories } from 'effect/persistence';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = [...Includes.environment, 'DEVELOPER_DIR', 'TOOLCHAINS', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET'] as const;
const TEXTURES = join(dirname(findPackageJSON(import.meta.url) ?? ''), 'textures');

// --- [OPERATIONS] ----------------------------------------------------------------------

const stripLlvm = (args: readonly string[]) =>
    Array.mapAccum(args, false, (skip, word) => {
        const flag = word === '-mllvm';
        return [!skip && flag, skip || flag ? [] : [word]] as const;
    })[1].flat();

const MetalCompiler = Object.assign(
    Effect.fnUntraced(function* (root: string, stated?: string) {
        const fs = yield* FileSystem.FileSystem;
        const base = Array.findFirst([process.env['METAL_AIR_CACHE_DIR'], process.env['CCHROOT']].filter(Predicate.isNotUndefined), String.isNonEmpty);
        const cacheName = 'metal-air';
        const metalCache = yield* Option.match(base, { onNone: () => UserDirectories.make().cache(cacheName), onSome: (dir) => Effect.succeed(join(dir, cacheName)) });
        const { capacity, getOrCompute, sidecar } = yield* ContentStore(root, join(metalCache, 'places'));
        const includes = new Includes({ root });
        const located = (path: string) => includes.located(resolve(root, path));
        const xcrun = (words: Array.NonEmptyReadonlyArray<string>, options?: Parameters<typeof runProcess<never, never>>[1]) => runProcess(['nice', 'xcrun', '--sdk', 'macosx', ...words], { cwd: root, accepts: ({ status }) => status._tag === 'Exited', ...options });
        const queried = Effect.map(
            Effect.forEach([['--show-sdk-build-version'], ['metal', '--version']] as const, (words) => xcrun(words, { accepts: (result) => result.hasExitCode(0) })),
            (ended) => ended.map(({ lines }) => lines[0]).join(' '),
        );
        const toolchain = stated ?? (yield* queried);
        const driver = [import.meta.url, import.meta.resolve('@rasm/nx-cpp/includes')].map((url) => hashFile(fileURLToPath(url)));
        const identity = [driver, toolchain, ENVIRONMENT.map((name) => process.env[name])];
        const configured = (args: readonly string[]) =>
            Array.takeWhile(args, (word) => word !== '--')
                .flatMap((word, index) => Array.fromNullishOr(word === '--config' ? args[index + 1] : /^--config=(.+)$/v.exec(word)?.[1]))
                .map(located);
        const invoke = Effect.fnUntraced(function* (words: readonly string[], output: string, configurations: readonly string[], unit: string) {
            const ended = yield* xcrun(['metal', ...words, '-MD', '-MF', `${output}.d`, '-o', output]);
            const rule = yield* NxWorkspace.readOptional(`${output}.d`);
            const files = rule.pipe(
                Option.map((listed) =>
                    listed
                        .replaceAll('\\\n', ' ')
                        .matchAll(/(?:\\[^\n]|[^\s\\])+/gv)
                        .drop(1)
                        .map(([path]) => located(path.replaceAll(/\\(?<literal>.)/gv, '$<literal>').replaceAll('$$', '$')))
                        .toArray(),
                ),
                Option.filter((paths) => paths.includes(located(unit))),
                Option.map((paths) => Array.dedupe([...configurations, ...paths])),
            );
            return { text: ended.stderr, failed: !ended.hasExitCode(0), files };
        });
        const headers = Array.map(['module.modulemap', 'textures.h'], (name) => hashFile(join(TEXTURES, name)));
        const textures = Effect.fnUntraced(function* (options: readonly string[], configurations: readonly string[]) {
            const cache = 'Modules';
            const modules = (directory: string) => ['-fmodules-validate-input-files-content', `-fmodules-cache-path=${directory}`];
            const emit = ['-Xclang', '-module-file-deps', '-Xclang', '-emit-module', '-Xclang', '-fmodule-name=textures', '-x', 'metal', '-c'];
            const key = hashObject([identity, headers, options, configurations.map((file) => hashFile(resolve(root, file))), modules(cache), emit]);
            const copied = yield* getOrCompute(hashObject([key, 'headers']), (output) => Effect.as(fs.copy(TEXTURES, output), { text: '', failed: false, files: Option.some([]) }));
            const directory = yield* fs.realPath(copied.at);
            const moduleCache = join(directory, cache);
            const unit = join(directory, 'module.modulemap');
            const flags = modules(moduleCache);
            const { at, failed } = yield* getOrCompute(
                key,
                (output) => invoke([...options, ...flags, ...emit, unit], output, configurations, unit),
                (path) => extname(path) === '.pcm' && NxWorkspace.isContained(relative(moduleCache, path)),
            );
            return failed ? flags : [...flags, '-Xclang', `-fmodule-file=${at}`];
        });
        const compiling = (mode: readonly string[], modules: typeof textures) =>
            Effect.fnUntraced(function* (unit: string, words: readonly string[]) {
                const [, flags] = Array.mapAccum(words.filter(Boolean), false, (operand, word) => {
                    const prefix = operand ? undefined : Includes.prefix(word);
                    const path = word.slice(prefix?.length ?? 0);
                    const search = operand || prefix !== undefined;
                    const value = path !== '' && (search || isAbsolute(path)) ? `${prefix ?? ''}${located(path)}` : word;
                    return [prefix === word, { value, search }] as const;
                });
                const options = flags.map(Struct.get('value'));
                const moduleOptions = stripLlvm(flags.flatMap(({ value, search }) => (search ? [] : [value])));
                const source = unit.endsWith('.metal') ? [unit] : ['-include', unit, '-x', 'metal', '/dev/null'];
                const configurations = configured(options);
                const loaded = yield* modules(moduleOptions, configurations);
                const args = [...options, ...loaded, ...mode, ...source];
                return yield* getOrCompute(hashObject([identity, headers, args]), (output) => invoke(args, output, configurations, unit));
            });
        const link = Effect.fnUntraced(function* (inputs: readonly string[], flags: readonly string[]) {
            const files = inputs.map(located);
            const options = flags.filter(Boolean);
            return yield* getOrCompute(hashObject([identity, 'link', options, files]), (output) =>
                Effect.map(xcrun(['metal', ...options, ...files, '-o', output]), (ended) => ({ text: ended.stderr, failed: !ended.hasExitCode(0), files: ended.hasExitCode(0) ? Option.some([...configured(options), ...files]) : Option.none() })),
            );
        });
        return { capacity, xcrun, sidecar, link, compile: compiling(['-fno-finite-loops', '-gline-tables-only', '-frecord-sources', '-c'], textures), analyze: compiling(['--analyze', '--analyzer-output', 'text'], () => Effect.succeed([])) };
    }),
    { environment: ENVIRONMENT, textures: TEXTURES },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MetalCompiler };
