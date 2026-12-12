import { Array, Match, Option, pipe, Result, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { DirectionProvider, ListNavigation, Typeahead } from 'effect/ui/kit';
import { Indexed } from '#/collection/indexed';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OptionRef = Html.ref('ListboxOption', 'div');

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ active: Schema.Option(Schema.Int), typeahead: Typeahead.State });

const Message = UiSchema.TaggedEnum({ Focused: {}, Navigated: { key: Schema.String }, Typed: { key: Schema.String }, Pressed: { position: Schema.Int }, Chose: {}, Rested: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Listbox = {
    of: <A, I>(item: Schema.Codec<A, I>) => {
        const Events = UiSchema.TaggedEnum({ Activated: { value: item } });
        return Html.component({
            name: 'Listbox',
            props: Schema.Struct({
                label: Schema.String,
                orientation: Schema.optional(ListNavigation.Orientation),
                items: Schema.NonEmptyArray(Schema.Struct({ value: item, label: Schema.String, description: Schema.optional(Schema.String), disabled: Schema.optional(Schema.Boolean) })),
            }),
            model: Model,
            message: Message,
            events: Events,
            reads: { locale: { provider: Messages.Locale, optional: true }, direction: { provider: DirectionProvider, optional: true } },
        }).make({
            init: () => ({ active: Option.none(), typeahead: Typeahead.initial }),
            update: ($, message) => {
                const open = Array.filterMap($.props.items, (entry, position) => (ListNavigation.available(entry) ? Result.succeed(position) : Result.failVoid));
                const rtl = Messages.direction($.reads) === 'rtl';
                const orientation = $.props.orientation ?? 'vertical';
                const shown = (active: number) => $.evolve({ active: Option.some(active) }).run(HtmlCommand.ScrollIntoView.make({ ref: OptionRef.at(active), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop));
                const activate = (position: number) =>
                    pipe(
                        Array.get($.props.items, position),
                        Option.filter((entry) => ListNavigation.available(entry)),
                        Option.match({ onNone: () => $.model, onSome: ({ value }) => $.evolve({ active: Option.some(position) }).emit(Events.Activated({ value })) }),
                    );
                return Message.match(message, {
                    Focused: () =>
                        Option.match($.model.active, {
                            onNone: () => Option.match(Array.head(open), { onNone: () => $.model, onSome: shown }),
                            onSome: () => $.model,
                        }),
                    Navigated: ({ key }) =>
                        pipe(
                            Option.fromUndefinedOr(ListNavigation.target(key, { at: Option.match($.model.active, { onNone: () => -1, onSome: (active) => open.indexOf(active) }), last: open.length - 1, orientation, rtl, loop: 'none' })),
                            Option.flatMap((at) => Array.get(open, at)),
                            Option.match({ onNone: () => $.model, onSome: shown }),
                        ),
                    Typed: ({ key }) => {
                        const typed = Typeahead.step(
                            $.model.typeahead,
                            key,
                            $.props.items,
                            Option.getOrElse($.model.active, () => -1),
                        );
                        const next = typed.index === -1 ? $.evolve({ typeahead: typed.state }) : shown(typed.index).evolve({ typeahead: typed.state });
                        return next.run(Typeahead.waitReset(() => Message.Rested()));
                    },
                    Pressed: ({ position }) => activate(position),
                    Chose: () => Option.match($.model.active, { onNone: () => $.model, onSome: activate }),
                    Rested: () => $.evolve({ typeahead: Typeahead.reset($.model.typeahead) }),
                });
            },
            view: (h, model) => {
                const orientation = h.props.orientation ?? 'vertical';
                return h.div
                    .attrs({
                        role: 'listbox',
                        tabindex: '0',
                        'data-surface': 'elevated',
                        'aria-label': h.props.label,
                        'aria-orientation': h.props.orientation,
                        'aria-activedescendant': Option.match(model.active, { onNone: () => undefined, onSome: (active) => h.id('option', active) }),
                    })
                    .on('focus', Message.Focused())
                    .on(
                        'keydown',
                        (event) =>
                            Match.value(event).pipe(
                                Match.when(
                                    (next) => ListNavigation.isKey(next, orientation),
                                    (next) => Message.Navigated({ key: next.key }),
                                ),
                                Match.when(
                                    (next) => next.key === 'Enter' || (next.key === ' ' && !Typeahead.isTyping(model.typeahead)),
                                    () => Message.Chose(),
                                ),
                                Match.when(Typeahead.isPrintable, (next) => Message.Typed({ key: next.key })),
                                Match.orElse(() => undefined),
                            ),
                        { preventDefault: true },
                    )
                    .children(
                        Indexed.entries(h.props.items).map((entry, position) => {
                            const selected = Option.contains(model.active, position);
                            return h.div
                                .key(entry.key)
                                .ref(OptionRef.at(position))
                                .attrs({
                                    id: h.id('option', position),
                                    role: 'option',
                                    'aria-selected': `${selected}`,
                                    'aria-disabled': entry.disabled === true ? 'true' : undefined,
                                    'aria-labelledby': h.id('label', position),
                                    'aria-describedby': entry.description === undefined ? undefined : h.id('description', position),
                                    'data-highlighted': selected ? '' : undefined,
                                    'data-disabled': entry.disabled === true ? '' : undefined,
                                })
                                .on('click', Message.Pressed({ position }))
                                .children(h.span.attr('id', h.id('label', position)).children(entry.label), entry.description === undefined ? undefined : h.span.attr('id', h.id('description', position)).children(entry.description));
                        }),
                    );
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Listbox };
