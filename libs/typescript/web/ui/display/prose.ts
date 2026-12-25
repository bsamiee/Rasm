import { Array, HashSet, Iterable, Match, Number, Option } from 'effect';
import { type Html, Markdown } from 'effect/ui/html';
import { decorate } from '#/decorate';

// --- [VALUES] --------------------------------------------------------------------------

const headingRoles = ['heading', 'subheading', 'title'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Prose<Msg, R, InlineR> extends Markdown.ViewConfig<Msg, R, InlineR> {
    readonly document: Markdown.Document;
    readonly level?: Markdown.HeadingLevel | undefined;
    readonly idPrefix?: string | undefined;
    readonly busy?: boolean | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const getText = (content: readonly Markdown.Inline[]): string => content.map((inline) => [...('value' in inline ? [inline.value] : []), ...('content' in inline ? [getText(inline.content)] : [])].join('')).join('');

const hasLink = (content: readonly Markdown.Inline[]): boolean => content.some((inline) => inline._tag === 'Link' || ('content' in inline && hasLink(inline.content)));

const getHeadings: (block: Markdown.Block) => readonly Markdown.Heading[] = Match.type<Markdown.Block>().pipe(
    Match.tag('Heading', (heading) => [heading]),
    Match.tag('List', ({ items }) => items.flatMap(({ blocks }) => blocks.flatMap(getHeadings))),
    Match.tag('Blockquote', 'Island', ({ blocks }) => blocks.flatMap(getHeadings)),
    Match.orElse(() => []),
);

const createHeadingIds = (headings: readonly Markdown.Heading[], idPrefix: string): ReadonlyMap<Markdown.Heading, string> =>
    new Map(
        Array.mapAccum(headings, HashSet.empty<string>(), (usedSlugs, heading) => {
            const text = getText(heading.content)
                .toLowerCase()
                .replaceAll(/[^\p{L}\p{M}\p{N}]+/gv, ' ')
                .trim()
                .replaceAll(' ', '-');
            const base = text === '' ? 'section' : text;
            const candidates = Iterable.makeBy((index) => (index === 0 ? base : `${base}-${index + 1}`));
            const slug = Option.getOrElse(
                Iterable.findFirst(candidates, (candidate) => !HashSet.has(usedSlugs, candidate)),
                () => base,
            );
            return [HashSet.add(usedSlugs, slug), [heading, `${idPrefix}${slug}`] as const];
        })[1],
    );

const Prose = <Msg, R = never, InlineR = R>(h: Html.H<Msg>, { document, level = 2, idPrefix, busy = false, views, islands, inlineIslands }: Prose<Msg, R, InlineR>) => {
    const headings = document.blocks.flatMap(getHeadings);
    const headingIds = createHeadingIds(headings, idPrefix === undefined ? '' : `${idPrefix}-`);
    const firstLevel = headings[0]?.level ?? 1;
    const defaultViews: Partial<Markdown.Views<Msg, R>> = {
        Heading: (_, heading, content) => {
            const depth = Number.max(0, heading.level - firstLevel);
            const id = headingIds.get(heading);
            return decorate(h.el(`h${Number.min(6, level + depth)}`), headingRoles[Number.min(depth, headingRoles.length - 1)] ?? 'title')
                .attr('id', id)
                .children(id === undefined || hasLink(heading.content) ? content : h.a.attr('href', `#${encodeURIComponent(id)}`).children(content));
        },
        Image: (_, image) => h.img.attrs({ src: image.url, alt: image.alt, title: Option.getOrUndefined(image.title), loading: 'lazy', decoding: 'async' }),
        InlineCode: (_, { value }) => decorate(h.code, 'code').attr('dir', 'auto').children(value),
        CodeBlock: (_, { value }) => decorate(h.pre, 'scroller').attrs({ tabindex: '0', dir: 'ltr' }).children(decorate(h.code, 'code').children(value)),
        ListItem: (_, { checked, blocks }, content) => {
            const [first] = blocks;
            const taskName = first?._tag === 'Paragraph' ? getText(first.content) : undefined;
            return h.li.children(Option.match(checked, { onNone: () => undefined, onSome: (done) => h.input.attrs({ type: 'checkbox', 'aria-label': taskName }).disabled(true).checked(done) }), content);
        },
        Table: (_, { headerRow }, header, rows) => {
            const label = headerRow.cells
                .map(({ content }) => getText(content).trim())
                .filter((title) => title !== '')
                .join(', ');
            return decorate(h.div, 'scroller')
                .attrs({ tabindex: '0', ...(label !== '' && { role: 'group', 'aria-label': label }) })
                .children(decorate(h.table, 'table').children(h.thead.children(header), h.tbody.children(rows)));
        },
    };
    return decorate(h.div, 'prose')
        .attr('aria-busy', busy ? 'true' : undefined)
        .children(Markdown.viewBlocks(h, document, { views: { ...defaultViews, ...views }, islands, inlineIslands }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Prose };
