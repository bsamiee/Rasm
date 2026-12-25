import { ScrollReveal } from '@rasm/web-interaction/scroll/reveal';
import { ScrollSpy } from '@rasm/web-interaction/scroll/spy';
import { Array, Effect, Option, Order, Schema, Stream, String } from 'effect';
import { Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { NavigationLinks } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const externalAddress = /^(?:[a-z][\w+\-.]*:|\/\/)/iv;

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Scrolled: ScrollSpy.Event.fields, FollowedSection: { section: Schema.String }, ChangedQuery: { query: Schema.String } });

const Events = UiSchema.TaggedEnum({ ChangedSection: { section: Schema.NullOr(Schema.String) } });

interface NavigationList<Msg, R = never> extends ListItem<Msg, R> {
    readonly href?: string | undefined;
    readonly links?: readonly NavigationList<Msg, R>[] | undefined;
    readonly folds?: 'open' | 'closed' | undefined;
}

// --- [ADDRESSES] -----------------------------------------------------------------------

const parsePath = (address: string): readonly string[] =>
    address
        .split(/[#?]/v, 1)
        .flatMap((path) => path.split('/'))
        .filter(String.isNonEmpty);

const isAncestorPath = (path: readonly string[], currentPath: readonly string[]): boolean => (path.length === 0 ? currentPath.length === 0 : path.every((segment, index) => segment === currentPath[index]));

const decodeFragment = Option.liftThrowable(decodeURIComponent);

const parseSection = ({ href = '' }: { readonly href?: string | undefined }, current: string | undefined): string | undefined => {
    const [address = '', fragment = ''] = href.split('#', 2);
    const isSamePage = address === '' || (!externalAddress.test(address) && (current === undefined || parsePath(address).join('/') === parsePath(current).join('/')));
    return isSamePage && fragment !== '' ? Option.getOrElse(decodeFragment(fragment), () => fragment) : undefined;
};

const flattenLinks = <Msg, R>(links: readonly NavigationList<Msg, R>[]): readonly NavigationList<Msg, R>[] => links.flatMap((link) => [link, ...flattenLinks(link.links ?? [])]);

const findCurrentPage = <Msg, R>(links: readonly NavigationList<Msg, R>[], current: string | undefined) => {
    const currentPath = current === undefined ? undefined : parsePath(current);
    const ancestors = links.flatMap((link) => {
        const path = parsePath(link.href ?? '');
        return link.href === undefined || currentPath === undefined || externalAddress.test(link.href) || parseSection(link, current) !== undefined || !isAncestorPath(path, currentPath) ? [] : [{ link, depth: path.length }];
    });
    return Array.match(ancestors, {
        onEmpty: () => undefined,
        onNonEmpty: (pages) => {
            const { link, depth } = Array.max(
                pages,
                Order.mapInput(Order.Number, (page: (typeof pages)[number]) => page.depth),
            );
            return { link, ariaCurrent: depth === currentPath?.length ? 'page' : 'true' } as const;
        },
    });
};

// --- [STATE] ---------------------------------------------------------------------------

const isFollowedInPanel = ({ altKey, ctrlKey, metaKey, shiftKey, target }: MouseEvent): boolean => !(altKey || ctrlKey || metaKey || shiftKey) && target instanceof Element && target.closest('[popover] a[href]') !== null;

const ClosePanels = Mount.makeStream('NavigationListClosePanels', { args: { current: Schema.optional(Schema.String) } }, (node: HTMLElement, _, changes) =>
    Stream.merge(changes.pipe(Stream.drop(1)), Stream.fromEventListener<MouseEvent>(node, 'click').pipe(Stream.filter(isFollowedInPanel))).pipe(
        Stream.runForEach(() => Effect.sync(() => node.querySelectorAll<HTMLElement>(':popover-open').forEach((panel) => panel.hidePopover()))),
        Stream.fromEffectDrain,
    ),
);

const NavigationState = Html.component({
    name: 'NavigationList',
    props: Schema.Struct({ sections: Schema.Array(Schema.String), orientation: Schema.Literals(['horizontal', 'vertical']) }),
    model: Schema.Struct({ currentSection: ScrollSpy.Event.fields.id, requestedSection: Schema.optional(Schema.String), query: Schema.String }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => ({ currentSection: Option.none(), query: '' }),
    update: { Scrolled: ($, { id, scrolled }) => $.evolve({ currentSection: id }).emit(...(scrolled ? [Events.ChangedSection({ section: Option.getOrNull(id) })] : [])), FollowedSection: ($, { section }) => $.evolve({ requestedSection: section }), ChangedQuery: ($, { query }) => $.evolve({ query }) },
    parts: (p, { currentSection, requestedSection, query }) => {
        const { sections, orientation } = p.props;
        const texts = LocaleProvider.text(p.reads.locale);
        return p.child(NavigationLinks, {
            props: { orientation },
            parts: (links) => ({
                ...links,
                currentSection: Option.getOrUndefined(currentSection),
                query: query.trim(),
                noResults: texts.noResults,
                panelId: (path: string) => p.id(`panel${path}`),
                root: p.part(links.root, (b) => b.onMount(ScrollReveal({ item: '[aria-current]' }))),
                body: p.part('div', (b) => (sections.length === 0 ? b : b.onMount(ScrollSpy({ item: 'id', ids: sections, requestedSection }).pipe(Mount.map(Message.Scrolled))))),
                sectionLink: p.part('a', (b, section: string | undefined) => (section === undefined ? b : b.on('click', () => Message.FollowedSection({ section })))),
                searchInput: p.part('input', (b) =>
                    b
                        .attrs({ type: 'search', 'aria-label': texts.search, placeholder: texts.searchPlaceholder })
                        .value(query)
                        .on('input', ({ value }) => Message.ChangedQuery({ query: value })),
                ),
            }),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const NavigationList = <Msg, R = never>(
    h: Html.H<Msg>,
    {
        key,
        label,
        links,
        presentation = 'column',
        current,
        onCurrent,
        rank,
    }: {
        readonly key?: string | undefined;
        readonly label: string;
        readonly links: readonly NavigationList<Msg, R>[];
        readonly presentation?: 'column' | 'bar' | 'path' | undefined;
        readonly current?: string | undefined;
        readonly onCurrent?: ((section: string | null) => Msg) | undefined;
        readonly rank?: ((links: readonly NavigationList<Msg, R>[], query: string) => readonly { readonly item: NavigationList<Msg, R> }[]) | undefined;
    },
) => {
    const allLinks = flattenLinks(links);
    const currentPage = presentation === 'path' ? undefined : findCurrentPage(allLinks, current);
    const sections = allLinks.flatMap((link) => Array.fromNullishOr(parseSection(link, current)));
    return NavigationState(h, {
        ...(key !== undefined && { key }),
        props: { sections, orientation: presentation === 'column' ? 'vertical' : 'horizontal' },
        onEmit: { ChangedSection: ({ section }) => onCurrent?.(section) },
        view: (navigation) => {
            const isSearching = rank !== undefined && navigation.query !== '';
            const visibleLinks = isSearching
                ? rank(
                      allLinks.filter(({ href }) => href !== undefined),
                      navigation.query,
                  ).map(({ item }) => item)
                : links;
            const readAriaCurrent = (link: NavigationList<Msg, R>) => {
                const section = parseSection(link, current);
                const location = section !== undefined && section === navigation.currentSection ? 'location' : undefined;
                const page = currentPage?.link === link ? currentPage.ariaCurrent : undefined;
                return location ?? (presentation === 'path' && link === links.at(-1) ? 'page' : page);
            };
            const hasCurrentLink = (link: NavigationList<Msg, R>): boolean => flattenLinks(link.links ?? []).some((descendant) => readAriaCurrent(descendant) !== undefined);
            const drawItem = (link: NavigationList<Msg, R>, path: string) => h.li.key(parseSection(link, current) ?? link.href ?? link.label).children(drawLink(link, path));
            const drawLinks = ({ label: name, links: children = [] }: NavigationList<Msg, R>, path: string): View.Content<Msg, R> =>
                h.ul
                    .key('links')
                    .attrs({ class: 'part-links', 'aria-label': name })
                    .children(children.map((link, index) => drawItem(link, `${path}-${index}`)));
            const drawAnchor = (link: NavigationList<Msg, R>) => {
                const ariaCurrent = readAriaCurrent(link);
                const isDisabled = link.disabled !== undefined && link.disabled !== false;
                const element = decorate(h.a.key('link'), 'item').attrs({ href: isDisabled ? undefined : link.href, role: isDisabled || link.href === undefined ? 'link' : undefined });
                return ListItem(h, link, navigation.sectionLink(navigation.link({ element, active: ariaCurrent !== undefined }), isDisabled ? undefined : parseSection(link, current)).attr('aria-current', ariaCurrent));
            };
            const drawPanel = (link: NavigationList<Msg, R>, path: string): View.Input<Msg, R> => {
                const id = navigation.panelId(path);
                return [
                    link.href === undefined ? undefined : drawAnchor(link),
                    link.href === undefined
                        ? ListItem(h, link, decorate(h.button.key('trigger'), 'item').attrs({ type: 'button', popovertarget: id, 'data-contains-current': hasCurrentLink(link) ? '' : undefined }))
                        : h.button.key('trigger').attrs({ class: 'part-trigger', type: 'button', popovertarget: id, 'aria-label': link.label }),
                    decorate(h.div.key('panel'), 'popup').attrs({ id, popover: 'auto' }).children(drawLinks(link, path)),
                ];
            };
            const drawDisclosure = (link: NavigationList<Msg, R>, path: string): View.Input<Msg, R> => [
                link.href === undefined ? undefined : drawAnchor(link),
                decorate(h.details.key('disclosure'), 'disclosure')
                    .attr('open', link.folds === 'open' || hasCurrentLink(link) || readAriaCurrent(link) !== undefined ? '' : undefined)
                    .children(link.href === undefined ? ListItem(h, link, decorate(h.summary, 'item').attr('data-contains-current', hasCurrentLink(link) ? '' : undefined)) : h.summary.attrs({ class: 'part-trigger', 'aria-label': link.label }), drawLinks(link, path)),
            ];
            const drawGroup = (link: NavigationList<Msg, R>, path: string): View.Input<Msg, R> => [link.href === undefined ? ListItem(h, link, decorate(h.div.key('heading'), 'item').attr('data-heading', '')) : drawAnchor(link), drawLinks(link, path)];
            const drawLink = (link: NavigationList<Msg, R>, path: string): View.Input<Msg, R> => {
                const isTopLevel = path.lastIndexOf('-') === 0;
                const drawInColumn = link.folds === undefined ? drawGroup : drawDisclosure;
                const drawNested = presentation !== 'column' && isTopLevel ? drawPanel : drawInColumn;
                return isSearching || link.links === undefined || link.links.length === 0 ? drawAnchor(link) : drawNested(link, path);
            };
            const hasPanels = presentation !== 'column' && links.some(({ links: children = [] }) => children.length > 0);
            const list = h.ul.key('links').attrs({ class: 'part-links' });
            return navigation
                .root(h.nav)
                .attrs({ class: 'part-NavigationList', 'aria-label': label, 'data-presentation': presentation })
                .onMount(ClosePanels({ current }))
                .children(
                    navigation
                        .body(h.div)
                        .class('part-navigation-body')
                        .children(
                            rank === undefined ? undefined : decorate(h.div.key('search'), 'inputGroup', { size: 's' }).children(navigation.searchInput(h.input)),
                            isSearching && visibleLinks.length === 0 ? h.p.key('no-results').attr('role', 'status').children(navigation.noResults) : (hasPanels ? list : navigation.list(list)).children(visibleLinks.map((link, index) => drawItem(link, `-${index}`))),
                        ),
                );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { NavigationList };
