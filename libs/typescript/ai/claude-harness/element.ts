import type { ElementChildren, ElementName, Elements, RenderChildren, RenderSurface } from 'claude-code';
import type { Effect } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Props<N extends ElementName> = Parameters<{ [S in RenderSurface]: N extends keyof Elements[S] ? Elements[S][N] : never }[RenderSurface]>[0];
type Handler<T, R> = [T] extends [never] ? never : T extends (...args: infer A) => unknown ? (...args: A) => Effect.Effect<unknown, Error | { readonly _tag: string }, R> : T;
type Child<R> = Element<R> | Exclude<RenderChildren, readonly RenderChildren[]>;
type Element<R = never> = {
    readonly [N in ElementName]: { readonly _tag: N } & {
        readonly [K in keyof Props<N>]: K extends keyof ElementChildren ? Child<R> | readonly Child<R>[] : Handler<NonNullable<Props<N>[K]>, R>;
    };
}[ElementName];

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Element };
