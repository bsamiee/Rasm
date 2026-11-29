import type { ElementChildren, ElementName, Elements, Frozen, PaneOpenArgs, RenderChildren, RenderComponent, RenderElement, RenderInput, RenderPropsOf, RenderSurface, ThemeScene, UiPointerInput } from 'claude-code';
import type { Effect, PlatformError, Record, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Props<N extends ElementName> = Parameters<{ [S in RenderSurface]: N extends keyof Elements[S] ? Elements[S][N] : never }[RenderSurface]>[0];
type Child<R, F> = Element<R, F> | Exclude<RenderChildren, readonly RenderChildren[]>;
type Element<R = never, F = never> = {
    readonly [N in ElementName]: { readonly _tag: N } & {
        readonly [K in keyof Props<N>]: K extends keyof ElementChildren ? Child<R, F> | readonly Child<R, F>[] : NonNullable<Props<N>[K]> extends (...args: infer A) => unknown ? (...args: A) => Effect.Effect<unknown, F, R> : Props<N>[K];
    };
}[ElementName];
type Row<C extends RenderComponent, S, R, F> = (e: Frozen<RenderInput<C>>, state: S, next: (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, PlatformError.PlatformError>) => Effect.Effect<Element<R, F> | RenderElement, F | PlatformError.PlatformError, R>;
type Render<S, R, F> = { readonly [C in Exclude<RenderComponent, 'Backdrop' | 'Pane'>]?: Row<C, S, R, F> } & {
    readonly state: Stream.Stream<S, F, R>;
    readonly Backdrop?: Record.ReadonlyRecord<ThemeScene['scene'], { readonly draw: Row<'Backdrop', S, R, F>; readonly pointer?: (e: Frozen<UiPointerInput>, state: S) => Effect.Effect<unknown, F, R> }>;
    readonly Pane?: Record.ReadonlyRecord<PaneOpenArgs['id'], Omit<PaneOpenArgs, 'id'> & { readonly draw: Row<'Pane', S, R, F>; readonly closes?: Effect.Effect<boolean, F, R> }>;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Element, Render, Row };
