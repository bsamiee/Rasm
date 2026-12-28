import { isAbsolute, join, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Clock, Effect, FileSystem, Option, Predicate, String, Struct } from 'effect';
import { UserDirectories } from 'effect/persistence';
import { CompilerCache } from '#/compiler-cache';
import { Includes } from '#/includes';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = [...Includes.environment, 'DEVELOPER_DIR', 'TOOLCHAINS', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET'] as const;
const DRIVER = [import.meta.url, import.meta.resolve('#/includes')].map((url) => hashFile(fileURLToPath(url)));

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
        const { permit, remember, sidecar } = yield* CompilerCache(root, join(metalCache, 'places'));
        const includes = new Includes({ root });
        const located = (path: string) => includes.located(resolve(root, path));
        const xcrun = (words: Array.NonEmptyReadonlyArray<string>, options?: Parameters<typeof runProcess<never, never>>[1]) => runProcess(['nice', 'xcrun', '--sdk', 'macosx', ...words], { cwd: root, accepts: ({ status }) => status._tag === 'Exited', ...options });
        const queried = Effect.map(
            Effect.forEach([['--show-sdk-build-version'], ['metal', '--version']] as const, (words) => xcrun(words, { accepts: (result) => result.hasExitCode(0) })),
            (ended) => ended.map(({ stdout }) => stdout.split('\n', 1).join('')).join(' '),
        );
        const toolchain = stated ?? (yield* queried);
        const identity = [DRIVER, toolchain, ENVIRONMENT.map((name) => process.env[name])];
        const configured = (options: readonly string[]) => {
            const { values } = parseArgs({ args: [...options], options: { config: { type: 'string', multiple: true } }, strict: false });
            return (values.config ?? []).filter(Predicate.isString).map(located);
        };
        const invoke = Effect.fnUntraced(function* (words: readonly string[], output: string, configurations: readonly string[]) {
            const [started, ended] = yield* permit(Effect.all([Clock.currentTimeMillis, xcrun(['metal', ...words, '-MD', '-MF', `${output}.d`, '-o', output])]));
            const rule = yield* NxWorkspace.readOptional(`${output}.d`);
            const files = Option.map(rule, (listed) =>
                Array.dedupe([
                    ...configurations,
                    ...listed
                        .replaceAll('\\\n', ' ')
                        .matchAll(/(?:\\[^\n]|[^\s\\])+/gv)
                        .toArray()
                        .slice(1)
                        .map(([path]) => located(path.replaceAll(/\\(?<literal>.)/gv, '$<literal>').replaceAll('$$', '$'))),
                ]),
            );
            return { started, text: ended.stderr, failed: !ended.hasExitCode(0), files };
        });
        const textures = Effect.fnUntraced(function* (folder: string, options: readonly string[], configurations: readonly string[]) {
            const headers = ['module.modulemap', 'textures.h'].map((name) => hashFile(join(folder, name)));
            const cache = 'Modules';
            const modules = (directory: string) => ['-fmodules-validate-input-files-content', `-fmodules-cache-path=${directory}`];
            const emit = ['-Xclang', '-module-file-deps', '-Xclang', '-emit-module', '-Xclang', '-fmodule-name=textures', '-x', 'metal', '-c'];
            const key = hashObject([identity, headers, options, configurations.map((file) => hashFile(resolve(root, file))), modules(cache), emit]);
            const copied = yield* remember(hashObject([key, 'headers']), (output) => Effect.as(fs.copy(folder, output), { started: 0, text: '', failed: false, files: Option.some([]) }));
            const flags = modules(join(copied.at, cache));
            return yield* remember(key, (output) => invoke([...options, ...flags, ...emit, join(copied.at, 'module.modulemap')], output, configurations)).pipe(Effect.map(({ at, failed }) => [...flags, ...(failed ? [] : ['-Xclang', `-fmodule-file=${at}`])]));
        });
        const compiling = (mode: readonly string[]) =>
            Effect.fnUntraced(function* (unit: string, words: readonly string[], folder?: string) {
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
                const loaded = yield* folder === undefined ? Effect.succeed([]) : textures(folder, moduleOptions, configurations);
                const args = [...options, ...loaded, ...mode, ...source];
                return yield* remember(hashObject([identity, args]), (output) => invoke(args, output, configurations).pipe(Effect.map((made) => ({ ...made, files: Option.filter(made.files, (files) => files.includes(located(unit))) }))));
            });
        const link = Effect.fnUntraced(function* (inputs: readonly string[], flags: readonly string[]) {
            const files = inputs.map(located);
            const options = flags.filter(Boolean);
            const read = [...configured(options), ...files];
            return yield* remember(hashObject([identity, 'link', options, files]), (output) =>
                permit(Effect.all([Clock.currentTimeMillis, xcrun(['metal', ...options, ...files, '-o', output])])).pipe(Effect.map(([started, ended]) => ({ started, text: ended.stderr, failed: !ended.hasExitCode(0), files: ended.hasExitCode(0) ? Option.some(read) : Option.none() }))),
            );
        });
        return { xcrun, permit, sidecar, link, compile: compiling(['-gline-tables-only', '-frecord-sources', '-c']), analyze: compiling(['--analyze', '--analyzer-output', 'text']) };
    }),
    { environment: ENVIRONMENT },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MetalCompiler };
