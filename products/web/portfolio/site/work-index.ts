import { NavigationList } from '@rasm/web-ui/navigation/list';
import { Part } from '@rasm/web-ui/part';
import { Array, UndefinedOr } from 'effect';
import type { Html } from 'effect/ui/html';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';
import { SiteRoute } from '#/site/route';

// --- [OPERATIONS] ----------------------------------------------------------------------

const WorkIndex = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entries: Portfolio['entries'];
        readonly active: typeof Portfolio.Entry.fields.id.Type | undefined;
        readonly href: (entry: typeof Portfolio.Entry.Type) => string;
        readonly workHref: string;
        readonly onPick: (href: string) => Msg;
        readonly onRest: (id: typeof Portfolio.Entry.fields.id.Type | undefined) => Msg;
    },
) => {
    const links = options.entries.map((entry) => ({ id: entry.id, label: Portfolio.Entry.label(entry), href: options.href(entry) }));
    const index = h.div.class('work-index');
    const heading = h.a.class('eyebrow', 'hint').attr('href', options.workHref).children('Index');
    return h.nav.attr('aria-label', 'Work index').children(
        Array.match(links, {
            onEmpty: () => index.children(heading, h.a.class('quiet-link').attr('href', options.workHref).children('Selected work')),
            onNonEmpty: (items) => [
                index.children(heading, NavigationList(h, { label: 'Projects', links: items, onCurrent: (section) => options.onRest(items.find(({ id }) => SiteRoute.anchor(id) === section)?.id) })),
                h.label.attrs({ 'data-row': 'between', 'data-surface': 'glass' }).children(
                    h.span.class('eyebrow').children('Index'),
                    Part(h.select, 'inputGroup')
                        .value(options.active ?? '')
                        .on('change', ({ value }) => UndefinedOr.map(items.find(({ id }) => id === value)?.href, options.onPick))
                        .children(
                            h.option.attrs({ disabled: '', value: '' }).children('Select'),
                            items.map(({ id, label }, position) =>
                                h.option
                                    .key(id)
                                    .attr('value', id)
                                    .children(`[${Labels.format.paddedNumber(position + 1, items.length)}] ${label}`),
                            ),
                        ),
                ),
            ],
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkIndex };
