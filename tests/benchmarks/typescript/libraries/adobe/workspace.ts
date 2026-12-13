import { dirname, join } from 'node:path';
import { Array, Effect, FileSystem } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Workspace = {
    entries: (count: number) =>
        Array.makeBy(count, (index) => ({
            tag: `t${index.toString(36).padStart(3, '0')}`,
            name: `Adobe Tool ${index}`,
            letter: String.fromCodePoint(97 + (index % 26)),
            unbound: index % 7 === 0,
            context: index % 9 === 0 ? 'TextContext' : 'DefaultContext',
            id: 1000 + index,
        })),
    write: Effect.fnUntraced(function* (documents: readonly { readonly path: string; readonly value: string | Uint8Array }[]) {
        const fs = yield* FileSystem.FileSystem;
        const root = yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-bench-adobe-' });
        yield* Effect.forEach(
            documents,
            ({ path, value }) =>
                fs.makeDirectory(dirname(join(root, path)), { recursive: true }).pipe(Effect.andThen(typeof value === 'string' ? fs.writeFileString(join(root, path), value) : fs.writeFile(join(root, path), value))),
            { discard: true },
        );
        return root;
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workspace };
