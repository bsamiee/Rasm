import { convertToReadOnly, convertToWritable, createReadOnlyTree, createStubbedProjectGraphAndFileMapCache, type ProjectNodesWithFiles } from '@nx/conformance/testing';
import { flushChanges, resetWorkspaceContext } from '@nx/devkit/internal';
import boundariesRule from '@rasm/conformance/boundaries/rule';
import targetsRule from '@rasm/conformance/targets/rule';
import { Micro } from '@rasm/testing/nx/micro';
import { Array, Effect, Order } from 'effect';
import { expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYERS = { layers: { libs: { dependsOn: ['libs'] }, products: { dependsOn: ['libs'], scoped: true } } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepare = Effect.fnUntraced(function* (count: number) {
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
    const operation = async () => {
        const targets = await targetsRule.implementation({ ...fixture, ruleOptions: undefined });
        const boundaries = await boundariesRule.implementation({ ...fixture, ruleOptions: LAYERS });
        return { targets: targets.details.violations, boundaries: boundaries.details.violations };
    };
    return {
        name: `conformance-rules:${count}-projects`,
        operation,
        verify: ({ targets, boundaries }: Awaited<ReturnType<typeof operation>>) => {
            const app = `app-${count - libCount - 1}`;
            expect(targets).toHaveLength(1);
            expect(targets[0]?.sourceProject).toBe('lib-0');
            expect(targets[0]?.message).toBe('lib-0:check defaultConfiguration "absent" is not defined in configurations');
            expect(boundaries.map(({ sourceProject }) => sourceProject)).toStrictEqual([app, app]);
            expect(boundaries.map(({ message }) => message).toSorted(Order.String)).toStrictEqual(['A dependency on an app project is forbidden (found "app-0")', `A project tagged with "scope:products/apps/${app}" can only depend on projects with tags: "layer:libs", "scope:products/apps/${app}" (found "app-0")`]);
            return Micro.digest({ targets: targets.map(({ message }) => message).toSorted(Order.String), boundaries: boundaries.map(({ message }) => message).toSorted(Order.String) });
        },
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it('evaluates targets and boundaries rules over small and large layered project graphs', (context) =>
    Effect.gen(function* () {
        const easy = yield* prepare(12);
        const hard = yield* prepare(120);
        yield* Effect.promise(() => Micro.run(context, [easy, hard]));
    }).pipe(Effect.scoped, Effect.runPromise));
