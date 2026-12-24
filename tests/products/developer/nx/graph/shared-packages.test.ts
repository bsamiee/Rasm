import { cpSync, globSync, readdirSync, renameSync, statSync } from 'node:fs';
import { createRequire } from 'node:module';
import { basename, dirname, join } from 'node:path';
import { arch, execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect } from 'effect';
import { hashFile } from 'nx/src/native';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const PATCHER = fileURLToPath(new URL(import.meta.resolve('@effect/tsgo/package.json')).href.replace(/package\.json$/v, 'dist/effect-tsgo.cjs'));
const COMPILER = fileURLToPath(import.meta.resolve('@typescript/native/package.json'));
const BINARIES = `@typescript/typescript-${platform}-${arch}`;

const it = Workspace.it.extend('compiler', ({ workspace }) => {
    const installed = dirname(createRequire(COMPILER).resolve(`${BINARIES}/package.json`));
    const modules = join(workspace.write({ 'package.json': '{ "name": "repository", "private": true }' }).root, 'node_modules');
    cpSync(dirname(COMPILER), join(modules, 'typescript'), { recursive: true });
    cpSync(installed, join(modules, BINARIES), { recursive: true });
    const [kept] = Array.getUnsafe([globSync('**/*.original', { cwd: installed })], 0);
    const binary = (kept ?? '').replace(/\.original$/v, '');
    const shared = join(modules, BINARIES, binary);
    renameSync(`${shared}.original`, shared);
    return { shared, files: readdirSync(dirname(shared)), stock: join(installed, `${binary}.original`), patched: join(installed, binary) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it('patches a compiler several checkouts share at once, whole at every moment another reads it', ({ workspace, compiler: { shared, files, stock, patched } }) =>
    Effect.gen(function* () {
        const seen = new Set<number | undefined>();
        const installs = Array.makeBy(4, () => run([execPath, PATCHER, 'patch', '--typescript'], { cwd: workspace.root }));
        const read = Effect.promise(() => new Promise<void>((resolve) => setImmediate(resolve))).pipe(Effect.andThen(Effect.sync(() => seen.add(statSync(shared, { throwIfNoEntry: false })?.size))), Effect.forever);
        yield* Effect.raceFirst(Effect.all(installs, { concurrency: 'unbounded' }), read);

        expect({ seen, installed: hashFile(shared), kept: hashFile(`${shared}.original`), files: readdirSync(dirname(shared)) }).toStrictEqual({
            seen: new Set([stock, patched].map((path) => statSync(path).size)),
            installed: hashFile(patched),
            kept: hashFile(stock),
            files: [...files, `${basename(shared)}.original`].toSorted(),
        });
    }).pipe(Effect.provide(layer), Effect.runPromise));
