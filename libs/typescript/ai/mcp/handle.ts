import { Context, type Effect, Option } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Handle extends Context.Service<
    Handle,
    {
        readonly id: string;
        readonly get: <A>(key: Context.Reference<A>) => Effect.Effect<A>;
        readonly set: <A>(key: Context.Reference<A>, value: A) => Effect.Effect<void>;
        readonly update: <A>(key: Context.Reference<A>, change: (current: A) => A) => Effect.Effect<void>;
        readonly modify: <A, B>(key: Context.Reference<A>, change: (current: A) => readonly [B, A]) => Effect.Effect<B>;
    }
>()('@rasm/mcp/handle') {
    static readonly current = Context.Reference<Option.Option<Handle['Service']>>('@rasm/mcp/handle/current', { defaultValue: Option.none });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Handle };
