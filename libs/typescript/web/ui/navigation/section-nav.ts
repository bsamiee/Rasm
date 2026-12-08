import { Array, Equal, Option, pipe, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { NavigationLinks, NavigationLinksProps } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

// --- [MODELS] --------------------------------------------------------------------------

const Pixels = Schema.TemplateLiteralParser([Schema.Finite, 'px']);

const Scrolling = Schema.Literals(['auto', 'scroll']);

const Current = Schema.Option(Schema.String);

const Message = UiSchema.TaggedEnum({ Placed: { id: Current }, Settled: { id: Current }, Requested: { id: Schema.String } });

const Events = UiSchema.TaggedEnum({ Navigated: { id: Current } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixels = (length: string) => Option.match(Schema.decodeUnknownOption(Pixels)(length), { onNone: () => 0, onSome: ([value]) => value });

const Spy = Mount.makeStream('SectionNavSpy', { args: { ids: Schema.NonEmptyArray(Schema.String), requested: Current } }, (node: HTMLElement, _, changes) =>
    changes.pipe(
        Stream.switchMap(({ ids, requested }) =>
            Stream.fromEventListener(node.ownerDocument, 'scrollend', { capture: true }).pipe(
                Stream.prepend([null]),
                Stream.map(() => {
                    const pixel = 1 / globalThis.devicePixelRatio;
                    const placed = Array.getSomes(
                        ids.map((id) =>
                            Option.map(Option.fromNullOr(node.ownerDocument.getElementById(id)), (section) => {
                                const container = pipe(
                                    Array.unfold(section.parentElement, (parent) =>
                                        pipe(
                                            Option.fromNullOr(parent),
                                            Option.filter((ancestor) => ancestor !== section.ownerDocument.body),
                                            Option.map((ancestor) => [ancestor, ancestor.parentElement] as const),
                                        ),
                                    ),
                                    Array.findFirst((ancestor) => Schema.is(Scrolling)(getComputedStyle(ancestor).overflowY)),
                                    Option.getOrElse(() => section.ownerDocument.scrollingElement ?? section.ownerDocument.documentElement),
                                );
                                const start = container === section.ownerDocument.scrollingElement ? 0 : container.getBoundingClientRect().top + container.clientTop;
                                const { top } = section.getBoundingClientRect();
                                const offset = top - start - pixels(getComputedStyle(container).scrollPaddingBlockStart) - pixels(getComputedStyle(section).scrollMarginBlockStart);
                                return {
                                    id,
                                    arrived: offset < pixel,
                                    shown: offset > -pixel && top < start + container.clientHeight,
                                    ended: Math.ceil(container.scrollTop + container.clientHeight) >= container.scrollHeight,
                                    chosen: Option.contains(requested, id) || section.matches(':target'),
                                };
                            }),
                        ),
                    );
                    return pipe(
                        Array.findFirst(placed, ({ ended, shown, chosen }) => ended && shown && chosen),
                        Option.orElse(() => Array.findLast(placed, ({ arrived, ended, shown }) => arrived || (ended && shown))),
                        Option.map(Struct.get('id')),
                    );
                }),
            ),
        ),
        Stream.zipWithIndex,
        Stream.map(([id, index]) => (index === 0 ? Message.Placed({ id }) : Message.Settled({ id }))),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SectionNav = Html.component({
    name: 'SectionNav',
    props: Schema.Struct({ ...NavigationLinksProps.fields, sections: Schema.NonEmptyArray(Schema.Struct({ id: Schema.String, label: Schema.String })) }),
    model: Schema.Struct({ current: Current, requested: Current }),
    message: Message,
    events: Events,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => ({ current: Option.none(), requested: Option.none() }),
    update: {
        Placed: ($, { id }) => $.evolve({ current: id }),
        Settled: ($, { id }) => $.evolve({ current: id }).emit(...(Equal.equals(id, $.model.current) ? [] : [Events.Navigated({ id })])),
        Requested: ($, { id }) => $.evolve({ requested: Option.some(id) }),
    },
    view: (h, { current, requested }) => {
        const { sections, orientation } = h.props;
        return NavigationLinks(h, {
            props: Struct.pick(h.props, Struct.keys(NavigationLinksProps.fields)),
            view: (links) =>
                links
                    .root(h.nav)
                    .attrs({ 'aria-label': Messages.builtin(h.reads.locale ?? undetermined).sections, 'data-section-nav': '' })
                    .onMount(Spy({ ids: Array.map(sections, Struct.get('id')), requested }))
                    .children(
                        links
                            .list(h.ul)
                            .attrs({ 'data-section-nav-list': '', 'data-orientation': orientation })
                            .children(
                                sections.map(({ id, label }) =>
                                    links.item(h.li.key(id)).children(
                                        links
                                            .link({ element: h.a.attrs({ href: `#${encodeURIComponent(id)}`, 'data-section-nav-link': '' }).on('click', () => Message.Requested({ id })), active: Option.contains(current, id) })
                                            .attr('aria-current', Option.contains(current, id) ? 'location' : undefined)
                                            .children(label),
                                    ),
                                ),
                            ),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SectionNav };
