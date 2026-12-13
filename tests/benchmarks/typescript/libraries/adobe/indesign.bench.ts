import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { readInDesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, type FileSystem, type Path, Result } from 'effect';
import { assert, describe, it } from 'vitest';
import { Workspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 1000);
const INSTALL = join('Applications', 'Adobe InDesign 2027');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/indesign', () => {
    it('keyboard shortcut set XML decode', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context<FileSystem.FileSystem | Path.Path>());
            const rows = yield* Effect.forEach(SIZES, (count) =>
                Effect.gen(function* () {
                    const entries = Workspace.entries(count);
                    const root = yield* Workspace.write([
                        {
                            path: join(INSTALL, 'Presets', 'InDesign Shortcut Sets', 'en_US', 'Default.indk'),
                            value: `<?xml version="1.0" encoding="UTF-8"?><shortcut-set>${Array.map(entries, ({ id, letter, context }) => `<shortcut><action-id value="${id} + 10"/><context>${context}</context><string>Cmd+Shift+${letter.toUpperCase()}</string></shortcut>`).join('\n')}</shortcut-set>`,
                        },
                    ]);
                    const read = readInDesignShortcuts({ url: pathToFileURL(`${join(root, INSTALL, 'Adobe InDesign 2027.app')}/`) });
                    return [
                        BenchmarkCase.async(bench, `readInDesignShortcuts ${count} entries`, {
                            work: () => run(read),
                            validate: (shortcuts) =>
                                assert.deepStrictEqual<unknown>(shortcuts, {
                                    rows: Array.filterMap(entries, ({ id, letter, context }) => (context === 'DefaultContext' ? Result.succeed([String(id + 10), { shortcut: { key: letter, modifiers: ['command', 'shift'] } }]) : Result.failVoid)),
                                }),
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
