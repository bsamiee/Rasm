import { findPackageJSON } from 'node:module';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, Option, Path } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readReference = (): Promise<string> =>
    Effect.gen(function* () {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const manifest = yield* Effect.fromOption(Option.fromNullishOr(findPackageJSON('uxp-after-effects', import.meta.url)), () => new Cause.NoSuchElementError(`uxp-after-effects resolves from no folder above ${import.meta.dirname}`));
        const pages = path.join(path.dirname(manifest), 'src', 'pages', 'after-effects-api');
        const found = yield* files.glob('**/*.md', { root: pages });
        const { stdout } = yield* run(['mq', '--aggregate', '--parallel-threshold', `${found.length}`, '--from-file', path.join(import.meta.dirname, 'declarations.mq'), '--output-format', 'jsonl', ...Array.map(found, (page) => path.join(pages, page))]);
        return stdout;
    }).pipe(Effect.provide(layer), Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readReference };
