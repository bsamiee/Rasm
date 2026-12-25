import { Array, Effect, Record, Schema, SchemaGetter } from 'effect';
import { Command, Component, Mount, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Keyframe = Schema.Struct({ opacity: Schema.optionalKey(Schema.Finite), x: Schema.optionalKey(Schema.String), y: Schema.optionalKey(Schema.String), scale: Schema.optionalKey(Schema.Finite), rotate: Schema.optionalKey(Schema.String), filter: Schema.optionalKey(Schema.String) });

const Events = UiSchema.TaggedEnum({ Settled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Item = Renderer.ref('PresenceItem');

const Stagger = Mount.make('PresenceStagger', { args: { index: Schema.Int, count: Schema.Int }, beforeCommit: true }, (node, { index, count }) =>
    Effect.sync(() => {
        const style = node instanceof HTMLElement || node instanceof SVGElement ? node.style : undefined;
        style?.setProperty('--stagger-index', `${index}`);
        style?.setProperty('--stagger-count', `${count}`);
        return Component.noop;
    }),
);

const properties = (side: 'enter' | 'exit', keyframe: typeof Keyframe.Type) => Record.fromEntries(Object.entries(keyframe).map(([property, value]) => [`--${side}-${property}`, `${value}`] as const));

const Presence = {
    Keyframe,
    style: ({ enter = {}, exit = {} }: { readonly enter?: typeof Keyframe.Type; readonly exit?: typeof Keyframe.Type }): Html.Style => ({ ...properties('enter', enter), ...properties('exit', exit) }),
    of: <A, I>({ item, key }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string }) => {
        const Items = Schema.Array(item);
        const Leaving = Schema.Struct({ key: Schema.String, item, after: Schema.NullOr(Schema.String) });
        const Message = UiSchema.TaggedEnum({ Changed: { previous: Items }, Exited: { key: Schema.String } });
        const draw = (items: readonly A[], held: readonly (typeof Leaving.Type)[], waits: boolean) => {
            const followers = Map.groupBy(held, ({ after }) => after);
            const followersOf = (anchor: string | null) => (followers.get(anchor) ?? []).map((entry) => ({ key: entry.key, item: entry.item, leaving: true }));
            const staying = items.map((each) => ({ key: key(each), item: each, leaving: false }));
            const arranged = [...followersOf(null), ...staying.flatMap((entry) => [entry, ...followersOf(entry.key)])];
            return waits && held.length > 0 ? arranged.filter((entry) => entry.leaving) : arranged;
        };
        return Html.component({
            name: 'Presence',
            props: Schema.Struct({ items: Items.pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'items come from the parent'), encode: SchemaGetter.succeed(null) })), appear: Schema.optionalKey(Schema.Boolean), wait: Schema.optionalKey(Schema.Boolean) }),
            model: Schema.Struct({ entered: Schema.Array(Schema.String), leaving: Schema.Array(Leaving) }),
            message: Message,
            events: Events,
        }).make({
            init: ({ props: { items, appear = false } }) => ({ entered: appear ? items.map(key) : [], leaving: [] }),
            onPropsChange: (_, { items }) => Message.Changed({ previous: items }),
            update: {
                Changed: ($, { previous }) => {
                    const { items, wait = false } = $.props;
                    const present = new Set(items.map(key));
                    const known = new Set($.model.leaving.map((entry) => entry.key));
                    const arranged = draw(previous, $.model.leaving, wait);
                    const anchors = Array.scan<(typeof arranged)[number], string | null>(arranged, null, (anchor, entry) => (present.has(entry.key) ? entry.key : anchor));
                    const leaving = Array.zip(arranged, anchors).flatMap(([entry, after]) => (present.has(entry.key) ? [] : [{ key: entry.key, item: entry.item, after }]));
                    const kept = new Set(wait && leaving.length > 0 ? [] : arranged.map((entry) => entry.key));
                    const exits = leaving.filter((entry) => !known.has(entry.key)).map((entry) => Command.map(HtmlCommand.WaitForAnimations.make({ ref: Item.at(entry.key) }), () => Message.Exited({ key: entry.key })));
                    return $.set({ entered: [...present].filter((each) => !kept.has(each)), leaving }).run(...exits);
                },
                Exited: ($, { key: left }) => {
                    const leaving = $.model.leaving.filter((entry) => entry.key !== left);
                    return $.evolve({ leaving }).emit(...(leaving.length === 0 && $.model.leaving.length > 0 ? [Events.Settled()] : []));
                },
            },
            parts: (p, { entered, leaving }) => {
                const { items, wait = false } = p.props;
                const order = new Map(entered.map((each, index) => [each, index]));
                return {
                    items: draw(items, leaving, wait),
                    item: p.part((b, entry: Omit<ReturnType<typeof draw>[number], 'item'>) => {
                        const index = order.get(entry.key);
                        const exiting = entry.leaving ? '' : undefined;
                        const own = b.ref(Item.at(entry.key)).attrs({ 'data-presence': index === undefined ? 'initial' : 'added', 'data-ending-style': exiting, inert: exiting });
                        return index === undefined || entered.length === items.length ? own : own.onMount(Stagger({ index, count: entered.length }));
                    }),
                };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presence };
