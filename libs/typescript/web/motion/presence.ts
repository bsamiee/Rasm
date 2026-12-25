import { Array, Record, Schema, SchemaGetter } from 'effect';
import { Command, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Offset = Schema.Struct({ opacity: Schema.optionalKey(Schema.Finite), x: Schema.optionalKey(Schema.String), y: Schema.optionalKey(Schema.String), scale: Schema.optionalKey(Schema.Finite), rotate: Schema.optionalKey(Schema.String), filter: Schema.optionalKey(Schema.String) });

const Events = UiSchema.TaggedEnum({ Settled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Item = Renderer.ref('PresenceItem');

const properties = (side: 'enter' | 'exit', offset: typeof Offset.Type) => Record.fromEntries(Object.entries(offset).map(([property, value]) => [`--${side}-${property}`, `${value}`] as const));

const Presence = {
    Offset,
    style: ({ enter = {}, exit = {} }: { readonly enter?: typeof Offset.Type; readonly exit?: typeof Offset.Type }): Html.Style => ({ ...properties('enter', enter), ...properties('exit', exit) }),
    of: <A, I>({ item, key }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string }) => {
        const Items = Schema.Array(item);
        const Leaving = Schema.Struct({ key: Schema.String, item, after: Schema.NullOr(Schema.String) });
        const Message = UiSchema.TaggedEnum({ Changed: { previous: Items }, Left: { key: Schema.String } });
        const arrange = (items: readonly A[], held: readonly (typeof Leaving.Type)[]) => {
            const followers = Map.groupBy(held, ({ after }) => after);
            const behind = (anchor: string | null) => (followers.get(anchor) ?? []).map((entry) => ({ key: entry.key, item: entry.item, leaving: true }));
            return [...behind(null), ...items.flatMap((each) => [{ key: key(each), item: each, leaving: false }, ...behind(key(each))])];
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
                    const present = new Set($.props.items.map(key));
                    const held = new Set(previous.map(key));
                    const known = new Set($.model.leaving.map((entry) => entry.key));
                    const shown = arrange(previous, $.model.leaving);
                    const anchors = Array.scan<(typeof shown)[number], string | null>(shown, null, (anchor, entry) => (present.has(entry.key) ? entry.key : anchor));
                    const leaving = Array.zip(shown, anchors).flatMap(([entry, after]) => (present.has(entry.key) ? [] : [{ key: entry.key, item: entry.item, after }]));
                    return $.set({ entered: $.props.items.map(key).filter((each) => !held.has(each)), leaving }).run(...leaving.flatMap((entry) => (known.has(entry.key) ? [] : [Command.map(HtmlCommand.WaitForAnimations.make({ ref: Item.at(entry.key) }), () => Message.Left({ key: entry.key }))])));
                },
                Left: ($, { key: left }) => {
                    const leaving = $.model.leaving.filter((entry) => entry.key !== left);
                    return $.evolve({ leaving }).emit(...(leaving.length === 0 && $.model.leaving.length > 0 ? [Events.Settled()] : []));
                },
            },
            parts: (p, { entered, leaving }) => {
                const { items, wait = false } = p.props;
                const shown = arrange(items, leaving);
                const added = new Set(entered);
                return {
                    items: wait && leaving.length > 0 ? shown.filter((entry) => entry.leaving) : shown,
                    item: p.part((b, entry: Omit<(typeof shown)[number], 'item'>) => {
                        const exiting = entry.leaving ? '' : undefined;
                        return b.ref(Item.at(entry.key)).attrs({ 'data-presence': added.has(entry.key) ? 'added' : 'initial', 'data-ending-style': exiting, inert: exiting });
                    }),
                };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presence };
