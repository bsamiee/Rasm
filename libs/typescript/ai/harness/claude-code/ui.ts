import { type Array, Context, Data, type Effect } from 'effect';
import type { makeUi } from '#/host/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Asked = Effect.Success<ReturnType<ReturnType<typeof makeUi>['service']['ask']>>;
type Answer<L> = {
    readonly [K in Asked['_tag']]: K extends 'Picked' ? Omit<Extract<Asked, { readonly _tag: K }>, 'labels'> & { readonly labels: Array.NonEmptyReadonlyArray<L> } : Extract<Asked, { readonly _tag: K }>;
}[Asked['_tag']];
interface Answers extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Answer<this['A']>;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Ui extends Context.Service<Ui, ReturnType<typeof makeUi>['service']>()('@rasm/claude-code/ui') {
    static readonly Answer = Data.taggedEnum<Answers>();
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ui };
