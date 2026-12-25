import type { ElementChildren, ElementName, Elements, RenderChildren, RenderSurface } from 'claude-code';
import { Data, type Effect } from 'effect';
import type { Failure } from '#/mod';

// --- [TYPES] ---------------------------------------------------------------------------

type Props<N extends ElementName> = Parameters<{ [S in RenderSurface]: N extends keyof Elements[S] ? Elements[S][N] : never }[RenderSurface]>[0];
type Child<R> = ModElement<R> | Exclude<RenderChildren, readonly RenderChildren[]>;
type ModElement<R = never> = {
    readonly [N in ElementName]: { readonly _tag: N } & {
        readonly [K in keyof Props<N>]: K extends keyof ElementChildren ? Child<R> | readonly Child<R>[] : NonNullable<Props<N>[K]> extends infer Value ? (Value extends (...args: infer A) => unknown ? (...args: A) => Effect.Effect<unknown, Failure, R> : Value) : never;
    };
}[ElementName];
interface ElementDefinition extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: ModElement<this['A']>;
}

const ModElement: { readonly [N in ElementName]: <R = never>(props: Omit<Extract<ModElement<R>, { readonly _tag: N }>, '_tag'>) => ModElement<NoInfer<R>> } = Data.taggedEnum<ElementDefinition>();

// --- [EXPORTS] -------------------------------------------------------------------------

export { ModElement };
