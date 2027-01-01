import { basename, dirname, join, resolve } from 'node:path';
import process, { platform } from 'node:process';
import type { ExecutorContext, ProjectGraphProjectNode } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { NxRuntime } from '@rasm/nx/runtime';
import { runProcess } from '@rasm/process/run';
import { Array, Config, Effect, FileSystem, Function, Predicate, Record } from 'effect';
import { UserDirectories } from 'effect/persistence';
import type { CommandLine } from 'effect/process';
import { Xcconfig } from '#/xcconfig';

// --- [VALUES] --------------------------------------------------------------------------

const CALLER_SETTINGS = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT', ...(platform === 'darwin' ? ['SDKROOT'] : [])]);
const LOCKED_FLAGS = ['-derivedDataPath', '-clonedSourcePackagesDirPath', '-testProductsPath'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runDeveloperTool = Effect.fnUntraced(function* <E = never, R = never>(
    [program, ...words]: readonly [program: string, ...args: readonly CommandLine.Word[]],
    { context, staged, ...options }: NonNullable<Parameters<typeof runProcess<E, R>>[1]> & { readonly staged?: ReadonlyMap<string, string>; readonly context?: Pick<ExecutorContext, 'targetName' | 'projectGraph'> & { readonly project: ProjectGraphProjectNode } } = {},
) {
    const inputs = context?.targetName === undefined ? [] : (context.project.data.targets?.[context.targetName]?.inputs ?? []);
    const names = inputs.flatMap((input) => (typeof input !== 'string' && 'externalDependencies' in input ? input.externalDependencies : []));
    const scanners = names.filter((name) => context?.projectGraph.externalNodes?.[name]?.type === 'swift-scanner').toSorted();
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const clearedVariables = Record.map(
        Record.filter(process.env, (_, name) => name.startsWith('NX_') || CALLER_SETTINGS.has(name)),
        Function.constUndefined,
    );
    const env = {
        ...clearedVariables,
        GIT_CONFIG_COUNT: `${count + 1}`,
        [`GIT_CONFIG_KEY_${count}`]: 'status.branch',
        [`GIT_CONFIG_VALUE_${count}`]: 'false',
        ...(platform === 'darwin' && program === 'swift' && { SDKROOT: Xcconfig.sdk }),
        ...(scanners.length > 0 && { INTERFACE_DIGEST_SCANNER: hashObject(scanners) }),
        ...options.env,
    };
    const run = (args: readonly CommandLine.Word[]) => runProcess([program, ...args], { ...options, env });
    const xcode = Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const args = words.includes('-derivedDataPath') && !words.includes('-clonedSourcePackagesDirPath') ? [...words, '-clonedSourcePackagesDirPath', join(yield* UserDirectories.make().cache('swift'), 'SourcePackages')] : words;
        const valuesOf = (flag: string) => args.flatMap((word, index) => (word === flag ? args.slice(index + 1, index + 2).filter(Predicate.isString) : [])).map((path) => resolve(options.cwd ?? '.', path));
        const products = valuesOf('-testProductsPath').at(-1);
        const isolated = products === undefined ? undefined : staged?.get(products);
        const locks = Array.dedupe(LOCKED_FLAGS.flatMap(valuesOf))
            .filter((path) => isolated === undefined || path !== products)
            .toSorted();
        yield* Effect.forEach(locks, (path) => NxRuntime.lock(`${path}.lock`), { discard: true });
        const published = isolated === undefined && products !== undefined && args.includes('build-for-testing') ? products : undefined;
        const output = published === undefined ? isolated : join(yield* fs.makeTempDirectoryScoped({ directory: dirname(published) }), basename(published));
        const result = yield* run(output === undefined ? args : args.with(args.lastIndexOf('-testProductsPath') + 1, output));
        yield* published !== undefined && output !== undefined ? install([[output, published]]) : Effect.void;
        return result;
    });
    const tool = basename(program);
    return yield* tool === 'xcodebuild' || (tool === 'xcrun' && words.includes('xcodebuild')) ? Effect.scoped(xcode) : run(words);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runDeveloperTool };
