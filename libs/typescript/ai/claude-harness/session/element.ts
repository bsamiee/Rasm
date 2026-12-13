import type { ElementChildren, ElementName, Elements, RenderChildren, RenderSurface } from 'claude-code';
import type { Effect } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Props<N extends ElementName> = Parameters<{ [S in RenderSurface]: N extends keyof Elements[S] ? Elements[S][N] : never }[RenderSurface]>[0];
type Child<R> = Element<R> | Exclude<RenderChildren, readonly RenderChildren[]>;
type Element<R = never> = {
    readonly [N in ElementName]: { readonly _tag: N } & {
        readonly [K in keyof Props<N>]: K extends keyof ElementChildren ? Child<R> | readonly Child<R>[] : NonNullable<Props<N>[K]> extends infer Value ? (Value extends (...args: infer A) => unknown ? (...args: A) => Effect.Effect<unknown, Error | { readonly _tag: string }, R> : Value) : never;
    };
}[ElementName];

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Element };
