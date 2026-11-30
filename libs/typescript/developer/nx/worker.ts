import { registerHooks } from 'node:module';
import { Effect } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Edge = readonly [url: string, specifier: string, parent: string];

// --- [OPERATIONS] ----------------------------------------------------------------------

const recorded = Effect.acquireRelease(
    Effect.sync(() => {
        const edges: Edge[] = [];
        const hooks = registerHooks({
            resolve: (specifier, context, nextResolve) => {
                const resolved = nextResolve(specifier, context);
                edges.push(...(context.parentURL === undefined ? [] : [[resolved.url, specifier, context.parentURL] as const]));
                return resolved;
            },
        });
        return { edges, hooks };
    }),
    ({ hooks }) => Effect.sync(() => hooks.deregister()),
).pipe(Effect.map(({ edges }): readonly Edge[] => edges));

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Edge, recorded };
