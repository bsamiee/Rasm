import { SectionNav } from '@rasm/web-ui/navigation/section-nav';
import { Array, Option, UndefinedOr } from 'effect';
import type { Html } from 'effect/ui/html';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';
import { SiteRoute } from '#/site/route';

// --- [OPERATIONS] ----------------------------------------------------------------------

const WorkIndex = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entries: readonly (typeof Portfolio.Entry)['Type'][];
        readonly active: (typeof Portfolio.Entry)['Type']['id'] | undefined;
        readonly href: (entry: (typeof Portfolio.Entry)['Type']) => string;
        readonly workHref: string;
        readonly onPick: (href: string) => Msg;
        readonly onRest: (id: (typeof Portfolio.Entry)['Type']['id'] | undefined) => Msg;
    },
) =>
    h.nav.attr('aria-label', 'Work index').children(
        h.div
            .class('work-index')
            .children(
                h.a.class('eyebrow', 'hint').attr('href', options.workHref).children('Index'),
                Array.match(options.entries, {
                    onEmpty: () => h.a.class('quiet-link').attr('href', options.workHref).children('Selected work'),
                    onNonEmpty: (entries) =>
                        SectionNav(h, {
                            key: 'sections',
                            props: { sections: Array.map(entries, (entry) => ({ id: SiteRoute.anchor(entry), label: Portfolio.Entry.label(entry), href: options.href(entry) })), orientation: 'vertical' },
                            onEmit: { Navigated: ({ id }) => options.onRest(entries.find((entry) => Option.contains(id, SiteRoute.anchor(entry)))?.id) },
                        }),
                }),
            ),
        Array.isReadonlyArrayNonEmpty(options.entries)
            ? h.label.attrs({ 'data-row': 'between', 'data-surface': 'glass' }).children(
                  h.span.class('eyebrow').children('Index'),
                  h.select
                      .attr('data-field-control', '')
                      .value(options.active ?? '')
                      .on('change', ({ value }) =>
                          UndefinedOr.map(
                              options.entries.find(({ id }) => id === value),
                              (entry) => options.onPick(options.href(entry)),
                          ),
                      )
                      .children(
                          h.option.attrs({ disabled: '', value: '' }).children('Select'),
                          options.entries.map((entry, index) =>
                              h.option
                                  .key(entry.id)
                                  .attr('value', entry.id)
                                  .children(`[${Labels.format.paddedNumber(index + 1, options.entries.length)}] ${Portfolio.Entry.label(entry)}`),
                          ),
                      ),
              )
            : undefined,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkIndex };
