import { Array, Effect, Record, Schema, SchemaGetter } from 'effect';
import { Command, Component, Mount, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const Item = Renderer.ref('PresenceItem');

// --- [TYPES] ---------------------------------------------------------------------------

const Keyframe = Schema.Struct({ opacity: Schema.optionalKey(Schema.Finite), x: Schema.optionalKey(Schema.String), y: Schema.optionalKey(Schema.String), scale: Schema.optionalKey(Schema.Finite), rotate: Schema.optionalKey(Schema.String), filter: Schema.optionalKey(Schema.String) });
const Events = UiSchema.TaggedEnum({ Settled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const properties = (side: 'enter' | 'exit', keyframe: typeof Keyframe.Type) => Record.fromEntries(Object.entries(keyframe).map(([property, value]) => [`--${side}-${property}`, `${value}`] as const));

const Stagger = Mount.make('PresenceStagger', { args: { index: Schema.Int, count: Schema.Int }, beforeCommit: true }, (node, { index, count }) =>
    Effect.sync(() => {
        const style = node instanceof HTMLElement || node instanceof SVGElement ? node.style : undefined;
        style?.setProperty('--stagger-index', `${index}`);
        style?.setProperty('--stagger-count', `${count}`);
        return Component.noop;
    }),
);

const Presence = {
    Keyframe,
    style: ({ enter = {}, exit = {} }: { readonly enter?: typeof Keyframe.Type; readonly exit?: typeof Keyframe.Type }): Html.Style => ({ ...properties('enter', enter), ...properties('exit', exit) }),
    of: <A, I>({ item, key }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string }) => {
        const Items = Schema.Array(item);
        const Leaving = Schema.Struct({ key: Schema.String, item, after: Schema.NullOr(Schema.String) });
        const Message = UiSchema.TaggedEnum({ Changed: { previous: Items }, Exited: { key: Schema.String } });
        const draw = (items: readonly A[], leavingItems: readonly (typeof Leaving.Type)[], shouldWait: boolean) => {
            const followers = Map.groupBy(leavingItems, ({ after }) => after);
            const followersOf = (anchor: string | null) => (followers.get(anchor) ?? []).map((entry) => ({ key: entry.key, item: entry.item, leaving: true }));
            const staying = items.map((each) => ({ key: key(each), item: each, leaving: false }));
            const entries = [...followersOf(null), ...staying.flatMap((entry) => [entry, ...followersOf(entry.key)])];
            return shouldWait && leavingItems.length > 0 ? entries.filter((entry) => entry.leaving) : entries;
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
                    const currentKeys = new Set(items.map(key));
                    const leavingKeys = new Set($.model.leaving.map((entry) => entry.key));
                    const previousEntries = draw(previous, $.model.leaving, wait);
                    const anchors = Array.scan<(typeof previousEntries)[number], string | null>(previousEntries, null, (anchor, entry) => (currentKeys.has(entry.key) ? entry.key : anchor));
                    const leaving = Array.zip(previousEntries, anchors).flatMap(([entry, after]) => (currentKeys.has(entry.key) ? [] : [{ key: entry.key, item: entry.item, after }]));
                    const previousKeys = new Set(wait && leaving.length > 0 ? [] : previousEntries.map((entry) => entry.key));
                    const exits = leaving.filter((entry) => !leavingKeys.has(entry.key)).map((entry) => Command.map(HtmlCommand.WaitForAnimations.make({ ref: Item.at(entry.key) }), () => Message.Exited({ key: entry.key })));
                    return $.set({ entered: [...currentKeys].filter((each) => !previousKeys.has(each)), leaving }).run(...exits);
                },
                Exited: ($, { key: exitedKey }) => {
                    const leaving = $.model.leaving.filter((entry) => entry.key !== exitedKey);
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
                        const endingStyle = entry.leaving ? '' : undefined;
                        const element = b.ref(Item.at(entry.key)).attrs({ 'data-presence': index === undefined ? 'initial' : 'added', 'data-ending-style': endingStyle, inert: endingStyle });
                        return index === undefined || entered.length === items.length ? element : element.onMount(Stagger({ index, count: entered.length }));
                    }),
                };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presence };
