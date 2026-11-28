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
type Keyed = 'Backdrop' | 'Pane';
type Redraw<C extends RenderComponent> = (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, PlatformError.PlatformError>;
type Row<C extends RenderComponent, S, R, F> = (e: Frozen<RenderInput<C>>, state: S, next: Redraw<C>) => Effect.Effect<Element<R, F> | RenderElement, F | PlatformError.PlatformError, R>;
type Rows<S, R, F> = { readonly [C in Exclude<RenderComponent, Keyed>]?: Row<C, S, R, F> };
interface Scene<S, R, F> {
    readonly draw: Row<'Backdrop', S, R, F>;
    readonly pointer?: (e: Frozen<UiPointerInput>, state: S) => Effect.Effect<unknown, F, R>;
}
interface Pane<S, R, F> extends Omit<PaneOpenArgs, 'id'> {
    readonly draw: Row<'Pane', S, R, F>;
    readonly closes?: Effect.Effect<boolean, F, R>;
}
type Render<S, R, F> = Rows<S, R, F> & {
    readonly state: Stream.Stream<S, F, R>;
    readonly Backdrop?: Record.ReadonlyRecord<ThemeScene['scene'], Scene<S, R, F>>;
    readonly Pane?: Record.ReadonlyRecord<PaneOpenArgs['id'], Pane<S, R, F>>;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Element, Render, Row, Rows };
