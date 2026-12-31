import { extname, join, relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cache, Effect, FileSystem, Option, Order, Struct } from 'effect';
import { CompilerCache } from '#/compiler-cache';
import { Includes } from '#/includes';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = [...Includes.environment, 'DEVELOPER_DIR', 'TOOLCHAINS', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const MetalCompiler = Object.assign(
    Effect.fnUntraced(function* (root: string, stated?: string) {
        const fs = yield* FileSystem.FileSystem;
        const { getOrCompute, sidecar } = yield* CompilerCache(root);
        const includes = new Includes({ root });
        const located = (path: string) => includes.located(resolve(root, path));
        const xcrun = (words: Array.NonEmptyReadonlyArray<string>, options?: Parameters<typeof runProcess<never, never>>[1]) => runProcess(['nice', 'xcrun', '--sdk', 'macosx', ...words], { cwd: root, accepts: ({ status }) => status._tag === 'Exited', ...options });

        const queried = Effect.map(
            Effect.forEach([['--show-sdk-build-version'], ['metal', '--version']] as const, (words) => xcrun(words, { accepts: (result) => result.hasExitCode(0) })),
            (ended) => ended.map(({ lines }) => lines[0]).join(' '),
        );

        const toolchain = stated ?? (yield* queried);
        const driver = [import.meta.url, import.meta.resolve('#/includes')].map((url) => hashFile(fileURLToPath(url)));
        const identity = [driver, toolchain, ENVIRONMENT.map((name) => process.env[name])];
        const configured = (args: readonly string[]) => Includes.inputs(args).map(located);

        const invoke = Effect.fnUntraced(function* (words: readonly string[], output: string, configurations: readonly string[], unit: string) {
            const ended = yield* xcrun(['metal', ...words, '-MD', '-MF', `${output}.d`, '-o', output]);
            const failed = !ended.hasExitCode(0);
            const rule = failed ? Option.none() : yield* NxWorkspace.readOptional(`${output}.d`);

            const files = rule.pipe(
                Option.map((listed) =>
                    listed
                        .replaceAll(/\\\r?\n/gv, ' ')
                        .matchAll(/(?:\\[^\n]|[^\s\\])+/gv)
                        .drop(1)
                        .map(([path]) => located(path.replaceAll(/\\(?<literal>.)/gv, '$<literal>').replaceAll('$$', '$')))
                        .toArray(),
                ),
                Option.filter((paths) => paths.includes(located(unit))),
                Option.map((paths) => Array.dedupe([...configurations, ...paths])),
            );

            return { text: ended.stderr, failed, files };
        });

        const textures = Effect.fnUntraced(function* ([folder, options, configurations]: readonly [string, readonly string[], readonly string[]]) {
            const entries = yield* fs.readDirectory(folder, { recursive: true });
            const headers = (yield* Effect.filter(entries, (name) => Effect.map(fs.stat(join(folder, name)), ({ type }) => type === 'File'))).toSorted(Order.String).map((name) => [name, hashFile(join(folder, name))] as const);
            const cache = 'Modules';
            const modules = (directory: string) => ['-fmodules-validate-input-files-content', `-fmodules-cache-path=${directory}`];
            const emit = ['-Xclang', '-module-file-deps', '-Xclang', '-emit-module', '-Xclang', '-fmodule-name=textures', '-x', 'metal', '-c'];
            const key = hashObject([identity, headers, options, configurations.map((file) => hashFile(resolve(root, file))), modules(cache), emit]);
            const copied = yield* getOrCompute(hashObject([key, 'headers']), (output) => Effect.as(fs.copy(folder, output), { text: '', failed: false, files: Option.some([]) }));
            const directory = yield* fs.realPath(copied.at);
            const moduleCache = join(directory, cache);
            const unit = join(directory, 'module.modulemap');
            const flags = modules(moduleCache);

            const module = yield* getOrCompute(
                key,
                (output) => invoke([...options, ...flags, ...emit, unit], output, configurations, unit),
                (path) => extname(path) === '.pcm' && NxWorkspace.isContained(relative(moduleCache, path)),
            );

            return { ...module, args: [...flags, '-Xclang', `-fmodule-file=${module.at}`] };
        });

        const textureModules = yield* Cache.make({ capacity: Infinity, lookup: textures });

        const compiling = (mode: readonly string[]) =>
            Effect.fnUntraced(function* (unit: string, words: readonly string[], folder?: string) {
                const flags = Includes.options(words, located).filter(({ word }) => word !== '');
                const options = flags.flatMap(Struct.get('args'));
                const moduleOptions = flags.flatMap(({ word, search, args }) => (search === undefined && word !== '-mllvm' ? args : []));
                const source = unit.endsWith('.metal') ? [unit] : ['-include', unit, '-x', 'metal', '/dev/null'];
                const configurations = configured(options);
                const loaded = folder === undefined ? undefined : yield* Cache.get(textureModules, [folder, moduleOptions, configurations]);
                const args = [...options, ...(loaded?.args ?? []), ...mode, ...source];
                return loaded?.failed === true
                    ? loaded
                    : yield* Effect.map(
                          getOrCompute(hashObject([identity, args]), (output) => invoke(args, output, configurations, unit)),
                          (compiled) => ({ ...compiled, text: (loaded?.text ?? '') + compiled.text }),
                      );
            });

        const link = Effect.fnUntraced(function* (inputs: readonly string[], flags: readonly string[]) {
            const files = inputs.map(located);
            const options = Includes.options(flags, located).flatMap(({ word, args }) => (word === '' ? [] : args));
            return yield* getOrCompute(hashObject([identity, 'link', options, files]), (output) =>
                Effect.map(xcrun(['metal', ...options, ...files, '-o', output]), (ended) => ({ text: ended.stderr, failed: !ended.hasExitCode(0), files: ended.hasExitCode(0) ? Option.some([...configured(options), ...files]) : Option.none() })),
            );
        });

        return { xcrun, sidecar, link, compile: compiling(['-gline-tables-only', '-frecord-sources', '-c']), analyze: compiling(['--analyze', '--analyzer-output', 'text']) };
    }),
    { environment: ENVIRONMENT },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MetalCompiler };
