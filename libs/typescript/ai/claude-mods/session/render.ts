import type { Frozen, PaneOpenArgs, RenderComponent, RenderElement, RenderInput, RenderPropsOf, ThemeScene, UiPointerInput } from 'claude-code';
import type { Effect, Record, Stream } from 'effect';
import type { ModError } from '#/errors';
import type { Failure } from '#/mod';
import type { ModElement } from '#/session/element';

// --- [TYPES] ---------------------------------------------------------------------------

type Row<C extends RenderComponent, S, R> = (e: Frozen<RenderInput<C>>, state: S, next: (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, ModError>) => Effect.Effect<ModElement<R> | RenderElement, Failure, R>;
type Render<S = never, R = never> = { readonly [C in Exclude<RenderComponent, 'Backdrop' | 'Pane'>]?: Row<C, S, R> } & {
    readonly state: Stream.Stream<S, Failure, R>;
    readonly Backdrop?: Record.ReadonlyRecord<ThemeScene['scene'], { readonly draw: Row<'Backdrop', S, R>; readonly pointer?: (e: Frozen<UiPointerInput>, state: S) => Effect.Effect<unknown, Failure, R> }>;
    readonly Pane?: Record.ReadonlyRecord<PaneOpenArgs['id'], Omit<PaneOpenArgs, 'id'> & { readonly draw: Row<'Pane', S, R>; readonly closes?: Effect.Effect<boolean, Failure, R> }>;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Render, Row };
