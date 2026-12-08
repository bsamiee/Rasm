import { Array, Match, Option, pipe, Result, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { ListNavigation, Typeahead } from 'effect/ui/kit';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OptionRef = Html.ref('ListboxOption', 'div');

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ active: Schema.Int, typeahead: Typeahead.State });

const Message = UiSchema.TaggedEnum({ Focused: {}, Navigated: { key: Schema.String }, Typed: { key: Schema.String }, Pressed: { position: Schema.Int }, Chose: {}, Settled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const of = <A, I>(item: Schema.Codec<A, I>) => {
    const Events = UiSchema.TaggedEnum({ Activated: { value: item } });
    return Html.component({
        name: 'Listbox',
        props: Schema.Struct({
            label: Schema.String,
            items: Schema.NonEmptyArray(Schema.Struct({ value: item, label: Schema.String, description: Schema.optional(Schema.String), disabled: Schema.optional(Schema.Boolean) })),
        }),
        model: Model,
        message: Message,
        events: Events,
    }).make({
        init: () => ({ active: -1, typeahead: Typeahead.initial }),
        update: ($, message) => {
            const open = Array.filterMap($.props.items, (entry, position) => (ListNavigation.available(entry) ? Result.succeed(position) : Result.failVoid));
            const shown = (active: number) => $.evolve({ active }).run(HtmlCommand.ScrollIntoView.make({ ref: OptionRef.at(active), options: { block: 'nearest' } }).pipe(Command.asNoop));
            const activate = (position: number) =>
                pipe(
                    Array.get($.props.items, position),
                    Option.filter((entry) => ListNavigation.available(entry)),
                    Option.match({ onNone: () => $.model, onSome: ({ value }) => $.evolve({ active: position }).emit(Events.Activated({ value })) }),
                );
            return Message.match(message, {
                Focused: () => ($.model.active === -1 ? Option.match(Array.head(open), { onNone: () => $.model, onSome: shown }) : $.model),
                Navigated: ({ key }) =>
                    pipe(
                        Option.fromUndefinedOr(ListNavigation.target(key, { at: open.indexOf($.model.active), last: open.length - 1, loop: 'none' })),
                        Option.flatMap((at) => Array.get(open, at)),
                        Option.match({ onNone: () => $.model, onSome: shown }),
                    ),
                Typed: ({ key }) => {
                    const typed = Typeahead.step($.model.typeahead, key, $.props.items, $.model.active);
                    const next = typed.index === -1 ? $.evolve({ typeahead: typed.state }) : shown(typed.index).evolve({ typeahead: typed.state });
                    return next.run(Typeahead.waitReset(() => Message.Settled()));
                },
                Pressed: ({ position }) => activate(position),
                Chose: () => activate($.model.active),
                Settled: () => $.evolve({ typeahead: Typeahead.reset($.model.typeahead) }),
            });
        },
        view: (h, model) =>
            h.div
                .attrs({ role: 'listbox', tabindex: '0', 'aria-label': h.props.label, 'aria-activedescendant': model.active === -1 ? undefined : h.id('option', model.active) })
                .on('focus', Message.Focused())
                .on(
                    'keydown',
                    (event) =>
                        Match.value(event).pipe(
                            Match.when(ListNavigation.isKey, ({ key }) => Message.Navigated({ key })),
                            Match.when(
                                ({ key }) => key === 'Enter' || (key === ' ' && !Typeahead.isTyping(model.typeahead)),
                                () => Message.Chose(),
                            ),
                            Match.when(Typeahead.isPrintable, ({ key }) => Message.Typed({ key })),
                            Match.orElse(() => undefined),
                        ),
                    { preventDefault: true },
                )
                .children(
                    h.props.items.map((entry, position) =>
                        h.div
                            .key(`${position}`)
                            .ref(OptionRef.at(position))
                            .attrs({
                                id: h.id('option', position),
                                role: 'option',
                                'aria-selected': `${position === model.active}`,
                                'aria-disabled': entry.disabled === true ? 'true' : undefined,
                                'aria-labelledby': h.id('label', position),
                                'aria-describedby': entry.description === undefined ? undefined : h.id('description', position),
                                'data-highlighted': position === model.active ? '' : undefined,
                                'data-disabled': entry.disabled === true ? '' : undefined,
                            })
                            .on('click', Message.Pressed({ position }))
                            .children(h.span.attr('id', h.id('label', position)).children(entry.label), entry.description === undefined ? undefined : h.span.attr('id', h.id('description', position)).children(entry.description)),
                    ),
                ),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Listbox = { of } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Listbox };
