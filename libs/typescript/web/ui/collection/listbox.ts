import { Array, Match, Option, Result, Schema, UndefinedOr } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { DirectionProvider, ListNavigation, Typeahead } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OptionRef = Html.ref('ListboxOption', 'div');

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ active: Schema.Option(Schema.Int), typeahead: Typeahead.State });

const Message = UiSchema.TaggedEnum({ Focused: {}, Navigated: { key: Schema.String }, Typed: { key: Schema.String }, Pressed: { position: Schema.Int }, Chose: {}, Rested: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const matchKeydown = Match.type<{ readonly event: Html.KeyPayload; readonly orientation: 'horizontal' | 'vertical'; readonly typing: boolean }>().pipe(
    Match.when(
        ({ event, orientation }) => ListNavigation.isKey(event, orientation),
        ({ event }) => Message.Navigated({ key: event.key }),
    ),
    Match.when(
        ({ event, typing }) => event.key === 'Enter' || (event.key === ' ' && !typing),
        () => Message.Chose(),
    ),
    Match.when(
        ({ event }) => Typeahead.isPrintable(event),
        ({ event }) => Message.Typed({ key: event.key }),
    ),
    Match.orElse(() => undefined),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Listbox = {
    of: <A, I>(item: Schema.Codec<A, I>) => {
        const Events = UiSchema.TaggedEnum({ Activated: { value: item } });
        return Html.component({
            name: 'Listbox',
            props: Schema.Struct({ label: Schema.String, orientation: Schema.optional(ListNavigation.Orientation), items: Schema.NonEmptyArray(Schema.Struct({ value: item, label: Schema.String, description: Schema.optional(Schema.String), disabled: Schema.optional(Schema.Boolean) })) }),
            model: Model,
            message: Message,
            events: Events,
            reads: { locale: { provider: Messages.Locale, optional: true }, direction: { provider: DirectionProvider, optional: true } },
        }).make({
            init: () => ({ active: Option.none(), typeahead: Typeahead.initial }),
            update: ($, message) => {
                const shown = (active: number) => $.evolve({ active: Option.some(active) }).run(HtmlCommand.ScrollIntoView.make({ ref: OptionRef.at(active), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop));
                const activate = (position: number) => Array.get($.props.items, position).pipe(Option.filter(ListNavigation.available), Option.match({ onNone: () => $.model, onSome: ({ value }) => $.evolve({ active: Option.some(position) }).emit(Events.Activated({ value })) }));
                return Message.match(message, {
                    Focused: () => (Option.isSome($.model.active) ? Option.none() : Array.findFirstIndex($.props.items, ListNavigation.available)).pipe(Option.match({ onNone: () => $.model, onSome: shown })),
                    Navigated: ({ key }) => {
                        const open = Array.filterMap($.props.items, (entry, position) => (ListNavigation.available(entry) ? Result.succeed(position) : Result.failVoid));
                        const at = Option.map($.model.active, (active) => open.indexOf(active)).pipe(Option.getOrElse(() => -1));
                        return Option.fromUndefinedOr(ListNavigation.target(key, { at, last: open.length - 1, orientation: $.props.orientation ?? 'vertical', rtl: Messages.direction($.reads) === 'rtl', loop: 'none' })).pipe(
                            Option.flatMap((position) => Array.get(open, position)),
                            Option.match({ onNone: () => $.model, onSome: shown }),
                        );
                    },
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
                    .attrs({ role: 'listbox', tabindex: '0', 'data-surface': 'elevated', 'aria-label': h.props.label, 'aria-orientation': h.props.orientation, 'aria-activedescendant': Option.match(model.active, { onNone: () => undefined, onSome: (active) => h.id('option', active) }) })
                    .on('focus', Message.Focused())
                    .on('keydown', (event) => matchKeydown({ event, orientation, typing: Typeahead.isTyping(model.typeahead) }), { preventDefault: true })
                    .children(
                        h.props.items.map((entry, position) => {
                            const selected = Option.contains(model.active, position);
                            const label = h.id('label', position);
                            const description = UndefinedOr.map(entry.description, (text) => h.span.attr('id', h.id('description', position)).children(text));
                            const disabled = entry.disabled === true;
                            return h.div
                                .key(String(position))
                                .ref(OptionRef.at(position))
                                .attrs({
                                    id: h.id('option', position),
                                    role: 'option',
                                    'aria-selected': `${selected}`,
                                    'aria-disabled': disabled ? 'true' : undefined,
                                    'aria-labelledby': label,
                                    'aria-describedby': entry.description === undefined ? undefined : h.id('description', position),
                                    'data-highlighted': selected ? '' : undefined,
                                    'data-disabled': disabled ? '' : undefined,
                                })
                                .on('click', Message.Pressed({ position }))
                                .children(h.span.attr('id', label).children(entry.label), description);
                        }),
                    );
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Listbox };
