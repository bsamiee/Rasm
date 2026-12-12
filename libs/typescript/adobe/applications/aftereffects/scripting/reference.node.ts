import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Path } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readReference = (): Promise<string> =>
    Effect.gen(function* () {
        const [files, path, pages] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.String('AFTER_EFFECTS_REFERENCE')]);
        const found = yield* files.glob('**/*.md', { root: pages });
        const { stdout } = yield* run(['mq', '--aggregate', '--parallel-threshold', `${found.length}`, '--from-file', path.join(import.meta.dirname, 'declarations.mq'), '--output-format', 'jsonl', ...Array.map(found, (page) => path.join(pages, page))]);
        return stdout;
    }).pipe(Effect.provide(layer), Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readReference };
