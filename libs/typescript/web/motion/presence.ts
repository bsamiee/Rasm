import { Array, Record, Schema } from 'effect';
import { Command, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Offset = Schema.Struct({ opacity: Schema.optionalKey(Schema.Finite), x: Schema.optionalKey(Schema.String), y: Schema.optionalKey(Schema.String), scale: Schema.optionalKey(Schema.Finite), rotate: Schema.optionalKey(Schema.String), filter: Schema.optionalKey(Schema.String) });

const Phase = Schema.Literals(['initial', 'added', 'leaving']);

const Message = UiSchema.TaggedEnum({ Changed: {}, Left: { key: Schema.String } });

const Events = UiSchema.TaggedEnum({ Settled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Item = Renderer.ref('PresenceItem');

const properties = (side: 'enter' | 'exit', offset: typeof Offset.Type) => Record.fromEntries(Object.entries(offset).map(([property, value]) => [`--${side}-${property}`, `${value}`] as const));

const Presence = {
    Offset,
    style: ({ enter = {}, exit = {} }: { readonly enter?: typeof Offset.Type; readonly exit?: typeof Offset.Type }): Html.Style => ({ ...properties('enter', enter), ...properties('exit', exit) }),
    of: <A, I>({ item, key }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string }) => {
        const Entry = Schema.Struct({ key: Schema.String, item, phase: Phase });
        return Html.component({ name: 'Presence', props: Schema.Struct({ items: Schema.Array(item), appear: Schema.optionalKey(Schema.Boolean), wait: Schema.optionalKey(Schema.Boolean) }), model: Schema.Struct({ entries: Schema.Array(Entry) }), message: Message, events: Events }).make({
            init: ({ props: { items, appear = false } }) => ({ entries: items.map((each) => ({ key: key(each), item: each, phase: appear ? ('added' as const) : ('initial' as const) })) }),
            onPropsChange: () => Message.Changed(),
            update: {
                Changed: ($) => {
                    const rendered = $.model.entries;
                    const present = new Map($.props.items.map((each) => [key(each), each]));
                    const phases = new Map(rendered.map((entry) => [entry.key, entry.phase]));
                    const anchors = Array.scan<(typeof rendered)[number], string | undefined>(rendered, undefined, (anchor, entry) => (present.has(entry.key) ? entry.key : anchor));
                    const leaving = Map.groupBy(
                        Array.zip(anchors, rendered).filter(([, entry]) => !present.has(entry.key)),
                        ([anchor]) => anchor,
                    );
                    const after = (anchor?: string) => (leaving.get(anchor) ?? []).map(([, entry]) => ({ ...entry, phase: 'leaving' as const }));
                    const next = [...after(), ...present.entries().flatMap(([each, held]) => [{ key: each, item: held, phase: phases.get(each) === 'initial' ? ('initial' as const) : ('added' as const) }, ...after(each)])];
                    return $.set({ entries: next }).run(...next.filter((entry) => entry.phase === 'leaving' && phases.get(entry.key) !== 'leaving').map((entry) => Command.map(HtmlCommand.WaitForAnimations.make({ ref: Item.at(entry.key) }), () => Message.Left({ key: entry.key }))));
                },
                Left: ($, { key: left }) => {
                    const next = $.model.entries.filter((entry) => entry.key !== left || entry.phase !== 'leaving');
                    return $.set({ entries: next }).emit(...(next.length < $.model.entries.length && next.every(({ phase }) => phase !== 'leaving') ? [Events.Settled()] : []));
                },
            },
            parts: (p, model) => {
                const leaving = model.entries.filter(({ phase }) => phase === 'leaving');
                return {
                    items: p.props.wait === true && leaving.length > 0 ? leaving : model.entries,
                    item: p.part((b, entry: Pick<typeof Entry.Type, 'key' | 'phase'>) => {
                        const exiting = entry.phase === 'leaving' ? '' : undefined;
                        return b.ref(Item.at(entry.key)).attrs({ 'data-presence': entry.phase, 'data-ending-style': exiting, inert: exiting });
                    }),
                };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presence };
