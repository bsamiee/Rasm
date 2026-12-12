import { readFileSync } from 'node:fs';
import { mkdir, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { resetWorkspaceContext } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { MicroGraph } from '@rasm/testing/nx/micro-graph';
import { Array, Effect, Equivalence, Formatter, MutableRef, Option, Order, Schema, Struct } from 'effect';
import { updateContextWithChangedFiles } from 'nx/src/utils/workspace-context';
import { type Bench, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspace = Effect.acquireRelease(
    Effect.promise(() => mkdtemp(join(tmpdir(), 'nx-micro-stamps-')).then((folder) => realpath(folder))),
    (folder) => Effect.sync(resetWorkspaceContext).pipe(Effect.andThen(Effect.promise(() => rm(folder, { recursive: true, force: true })))),
);

const prepare = Effect.fnUntraced(function* (bench: Bench, count: number) {
    const folder = yield* workspace;
    const roots = Array.makeBy(count, MicroGraph.root);
    const files = roots.map((root) => `${root}/package.json`);
    const inputs = roots.flatMap((root) => Array.makeBy(6, (index) => [`${root}/source-${index}.ts`, `export const value = ${index};\n`] as const));
    yield* Effect.promise(() => mkdir(join(folder, '.nx/workspace-data'), { recursive: true }));
    yield* Effect.forEach(roots, (root) => Effect.promise(() => mkdir(join(folder, root), { recursive: true })), { discard: true, concurrency: 'unbounded' });
    yield* Effect.forEach(
        [['package.json', Formatter.formatJson({ name: 'nx-micro-stamps', private: true, workspaces: ['libs/*/*'] })], ['nx.json', '{}'], ...files.map((file) => [file, Formatter.formatJson({ name: basename(dirname(file)) })] as const), ...inputs] as const,
        ([file, contents]) => Effect.promise(() => writeFile(join(folder, file), contents)),
        { discard: true, concurrency: 'unbounded' },
    );
    const reads = MutableRef.make(0);
    const plugin = Plugin({
        name: 'nx-micro-stamps',
        glob: 'libs/**/package.json',
        options: Schema.Struct({}),
        nodes: () => (file) => {
            MutableRef.increment(reads);
            const root = dirname(file);
            const source = `${root}/source-0.ts`;
            return {
                projects: { [root]: { name: basename(root), metadata: { stampInput: readFileSync(join(folder, source), 'utf-8') } } },
                sources: [`${root}/*.ts`, file],
                listings: [`${root}/*.ts`],
                installed: [join(folder, 'package.json')],
                environment: ['NODE_ENV', 'NX_DAEMON'],
            };
        },
    });
    const [, createNodes] = Option.getOrThrow(Option.fromUndefinedOr(plugin.createNodes));
    const operation = () => Promise.resolve(createNodes(files, {}, { workspaceRoot: folder, nxJsonConfiguration: MicroGraph.nxJson }));
    yield* Effect.promise(operation);
    Oracle.verify(`cold plugin reads of ${count} projects`, MutableRef.get(reads) === count);
    const invalidate = Effect.gen(function* () {
        const root = MicroGraph.root(0);
        const source = `${root}/source-0.ts`;
        const changed = 'export const value = 42;\n';
        yield* Effect.promise(() => writeFile(join(folder, source), changed));
        yield* Effect.promise(() => updateContextWithChangedFiles(folder, [], [source], []));
        const rows = yield* Effect.promise(operation);
        Oracle.verify(`one stamp invalidated of ${count} projects`, MutableRef.get(reads) === count + 1 && rows.some(([file, result]) => file === `${root}/package.json` && result.projects?.[root]?.metadata?.['stampInput'] === changed));
    });
    const registration = BenchmarkCase.async(bench, `plugin-stamps:${count}-projects`, {
        work: operation,
        validate: (rows) => MutableRef.get(reads) === count && Equivalence.Array(Equivalence.String)(rows.map(([file]) => file).toSorted(Order.String), files.toSorted(Order.String)) && rows.every(([file, result]) => result.projects?.[dirname(file)]?.metadata?.['stampInput'] === 'export const value = 0;\n'),
        fingerprint: (rows) => rows.toSorted(Order.mapInput(Order.String, ([file]) => file)),
    });
    return { registration, invalidate };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it('revalidates real plugin cache stamps for source, listing, installed and environment trackers', ({ bench }) =>
    Effect.gen(function* () {
        const cases = yield* Effect.forEach([4, 40], (count) => prepare(bench, count));
        const registrations = cases.map(Struct.get('registration'));
        Oracle.scale(yield* Effect.promise(() => bench.compare(...registrations)), registrations);
        yield* Effect.forEach(cases, Struct.get('invalidate'), { discard: true });
    }).pipe(Effect.scoped, Effect.runPromise));
