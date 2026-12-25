import { translate } from '@rasm/format/translate';
import { Array, Effect, Equal, Function, Option, pipe, Ref, Result, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { NavigationLinks, NavigationLinksProps } from 'effect/ui/kit';
import { LocaleProvider } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

const isScrolling = Schema.is(Schema.Literals(['auto', 'scroll']));

const Current = Schema.Option(Schema.String);

const Message = UiSchema.TaggedEnum({ Placed: { id: Current }, Rested: { id: Current }, Requested: { id: Schema.String } });

const Events = UiSchema.TaggedEnum({ Navigated: { id: Current } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate('en', { sections: 'On this page' }, { ar: { sections: 'في هذه الصفحة' }, fa: { sections: 'در این صفحه' } });

const pixels = (length: string): number => {
    const parsed = Number.parseFloat(length);
    return Number.isFinite(parsed) ? parsed : 0;
};

const measure = (node: HTMLElement, state: { readonly ids: readonly string[]; readonly requested: typeof Current.Type }): typeof Current.Type => {
    const pixel = 1 / (globalThis.devicePixelRatio || 1);
    const sections = Array.filterMap(state.ids, (id) => Result.fromNullishOr(node.ownerDocument.getElementById(id), Function.constVoid).pipe(Result.map((section) => ({ id, section }))));
    return Array.match(sections, {
        onEmpty: Option.none,
        onNonEmpty: (present) => {
            const first = Array.headNonEmpty(present).section;
            const container = pipe(
                Array.unfold(first.parentElement, (parent) =>
                    pipe(
                        Option.fromNullOr(parent),
                        Option.filter((ancestor) => ancestor !== first.ownerDocument.body),
                        Option.map((ancestor) => [ancestor, ancestor.parentElement] as const),
                    ),
                ),
                Array.findFirst((ancestor) => isScrolling(getComputedStyle(ancestor).overflowY)),
                Option.getOrElse(() => first.ownerDocument.scrollingElement ?? first.ownerDocument.documentElement),
            );
            const start = container === node.ownerDocument.scrollingElement ? 0 : container.getBoundingClientRect().top + container.clientTop;
            const containerPadding = pixels(getComputedStyle(container).scrollPaddingBlockStart);
            const ended = Math.ceil(container.scrollTop + container.clientHeight) >= container.scrollHeight;
            const placed = present.map(({ id, section }) => {
                const { top } = section.getBoundingClientRect();
                const offset = top - start - containerPadding - pixels(getComputedStyle(section).scrollMarginBlockStart);
                return { id, arrived: offset < pixel, shown: offset > -pixel && top < start + container.clientHeight, chosen: Option.contains(state.requested, id) || section.matches(':target') };
            });
            return pipe(
                Array.findFirst(placed, ({ shown, chosen }) => ended && shown && chosen),
                Option.orElse(() => Array.findLast(placed, ({ arrived, shown }) => arrived || (ended && shown))),
                Option.map(Struct.get('id')),
            );
        },
    });
};

const Spy = Mount.makeStream('SectionNavSpy', { args: { ids: Schema.NonEmptyArray(Schema.String), requested: Current } }, (node: HTMLElement, initial, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const latest = yield* Ref.make(initial);
            yield* Stream.runForEach(changes, (next) => Ref.set(latest, next)).pipe(Effect.forkScoped);
            return Stream.fromEventListener(node.ownerDocument, 'scrollend', { capture: true }).pipe(
                Stream.prepend([null]),
                Stream.zipWithIndex,
                Stream.mapEffect(([, index]) => Ref.get(latest).pipe(Effect.map((current) => (index === 0 ? Message.Placed({ id: measure(node, current) }) : Message.Rested({ id: measure(node, current) }))))),
            );
        }),
    ),
);

const SectionNav = Html.component({
    name: 'SectionNav',
    props: Schema.Struct({ ...NavigationLinksProps.fields, sections: Schema.NonEmptyArray(Schema.Struct({ id: Schema.String, label: Schema.String, href: Schema.optional(Schema.String) })) }),
    model: Schema.Struct({ current: Current, requested: Current }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => ({ current: Option.none(), requested: Option.none() }),
    update: { Placed: ($, { id }) => $.evolve({ current: id }), Rested: ($, { id }) => $.evolve({ current: id }).emit(...(Equal.equals(id, $.model.current) ? [] : [Events.Navigated({ id })])), Requested: ($, { id }) => $.evolve({ requested: Option.some(id) }) },
    view: (h, { current, requested }) => {
        const { sections, orientation } = h.props;
        return NavigationLinks(h, {
            props: Struct.pick(h.props, Struct.keys(NavigationLinksProps.fields)),
            view: (links) =>
                links
                    .root(h.nav)
                    .attrs({ 'aria-label': texts(h.reads.locale).sections, 'data-section-nav': '' })
                    .onMount(Spy({ ids: Array.map(sections, Struct.get('id')), requested }))
                    .children(
                        links
                            .list(h.ul)
                            .attrs({ 'data-section-nav-list': '', 'data-orientation': orientation })
                            .children(
                                sections.map(({ id, label, href = `#${encodeURIComponent(id)}` }) =>
                                    links.item(h.li.key(id)).children(
                                        links
                                            .link({ element: h.a.attrs({ href, 'data-section-nav-link': '' }).on('click', () => Message.Requested({ id })), active: Option.contains(current, id) })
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
