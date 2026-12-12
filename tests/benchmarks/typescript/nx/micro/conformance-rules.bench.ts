import { convertToReadOnly, convertToWritable, createReadOnlyTree, createStubbedProjectGraphAndFileMapCache, type ProjectNodesWithFiles } from '@nx/conformance/testing';
import { flushChanges, resetWorkspaceContext } from '@nx/devkit/internal';
import boundariesRule from '@rasm/conformance/boundaries/rule';
import targetsRule from '@rasm/conformance/targets/rule';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Equivalence, Order } from 'effect';
import { type Bench, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYERS = { layers: { libs: { dependsOn: ['libs'] }, products: { dependsOn: ['libs'], scoped: true } } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameNames = Equivalence.Array(Equivalence.String);
const messages = (violations: readonly { readonly message: string }[]) => violations.map(({ message }) => message).toSorted(Order.String);

const prepare = Effect.fnUntraced(function* (bench: Bench, count: number) {
    const { tree } = yield* Effect.acquireRelease(
        Effect.promise(() => createReadOnlyTree()),
        ({ cleanup }) =>
            Effect.sync(() => {
                resetWorkspaceContext();
                cleanup();
            }),
    );
    const writable = convertToWritable(tree);
    const libCount = Math.floor(count * 0.7);
    const nodes = Array.makeBy(count, (index): ProjectNodesWithFiles => {
        const isLib = index < libCount;
        const name = isLib ? `lib-${index}` : `app-${index - libCount}`;
        const root = isLib ? `libs/typescript/${name}` : `products/apps/${name}`;
        return {
            projectNode: {
                name,
                type: isLib ? 'lib' : 'app',
                data: {
                    root,
                    targets: {
                        build: { cache: true, dependsOn: ['^build'] },
                        check: { dependsOn: ['build'], ...(index === 0 && { defaultConfiguration: 'absent' }) },
                    },
                },
            },
            projectFiles: [{ projectRootRelativeFile: 'entry.ts', depsItCreates: index === 0 ? [] : [index === count - 1 ? 'app-0' : `lib-${Math.min(index - 1, libCount - 1)}`] }],
        };
    });
    const { projectGraph, fileMapCache } = yield* Effect.promise(() => createStubbedProjectGraphAndFileMapCache(writable, nodes));
    yield* Effect.sync(() => flushChanges(writable.root, writable.listChanges()));
    const fixture = { tree: convertToReadOnly(writable), projectGraph, fileMapCache };
    const app = `app-${count - libCount - 1}`;
    return BenchmarkCase.async(bench, `conformance-rules:${count}-projects`, {
        work: async () => {
            const targets = await targetsRule.implementation({ ...fixture, ruleOptions: undefined });
            const boundaries = await boundariesRule.implementation({ ...fixture, ruleOptions: LAYERS });
            return { targets: targets.details.violations, boundaries: boundaries.details.violations };
        },
        validate: ({ targets, boundaries }) =>
            targets.every(({ sourceProject }) => sourceProject === 'lib-0') &&
            boundaries.every(({ sourceProject }) => sourceProject === app) &&
            sameNames(messages(targets), ['lib-0:check defaultConfiguration "absent" is not defined in configurations']) &&
            sameNames(messages(boundaries), ['A dependency on an app project is forbidden (found "app-0")', `A project tagged with "scope:products/apps/${app}" can only depend on projects with tags: "layer:libs", "scope:products/apps/${app}" (found "app-0")`]),
        fingerprint: ({ targets, boundaries }) => ({ targets: messages(targets), boundaries: messages(boundaries) }),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it('evaluates targets and boundaries rules over small and large layered project graphs', ({ bench }) =>
    Effect.gen(function* () {
        const registrations = yield* Effect.forEach([12, 120], (count) => prepare(bench, count));
        Oracle.scale(yield* Effect.promise(() => bench.compare(...registrations)), registrations);
    }).pipe(Effect.scoped, Effect.runPromise));
