import { SectionNav } from '@rasm/web-ui/navigation/section-nav';
import { Array, Option, Schema } from 'effect';
import type { Html } from 'effect/ui/html';
import { Labels } from '#/model/labels';
import type { Portfolio } from '#/model/portfolio';
import { SiteNavigation } from '#/site/navigation';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeAnchor = Schema.encodeSync(SiteNavigation.Anchor);
const decodeAnchor = Schema.decodeUnknownOption(SiteNavigation.Anchor);

// --- [COMPOSITION] ---------------------------------------------------------------------

const WorkIndex = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entries: readonly (typeof Portfolio.Entry)['Type'][];
        readonly active: (typeof Portfolio.Entry)['Type']['id'] | null;
        readonly onJump: (entry: (typeof Portfolio.Entry)['Type']) => Msg;
        readonly onRested: (project: Option.Option<(typeof Portfolio.Entry)['Type']['id']>) => Msg;
    },
) =>
    h.nav.attr('aria-label', 'Work index').children(
        h.div.class('work-index').children(
            h.a.class('eyebrow', 'hint').attr('href', SiteNavigation.workAnchor.href).children('Index'),
            Array.match(options.entries, {
                onEmpty: () => h.a.class('quiet-link').attr('href', SiteNavigation.workAnchor.href).children('Selected work'),
                onNonEmpty: (listed) =>
                    SectionNav(h, {
                        key: 'sections',
                        props: { sections: Array.map(listed, (entry) => ({ id: encodeAnchor(entry.id), label: Labels.entryTitle(entry) })), orientation: 'vertical' },
                        onEmit: { Navigated: ({ id }) => options.onRested(Option.flatMap(id, decodeAnchor)) },
                    }),
            }),
        ),
        Array.isReadonlyArrayNonEmpty(options.entries)
            ? h.label.attrs({ 'data-row': 'between', 'data-surface': 'glass' }).children(
                  h.span.class('eyebrow').children('Index'),
                  h.select
                      .attr('data-field-control', '')
                      .value(options.active ?? '')
                      .on('change', ({ value }) => Array.findFirst(options.entries, ({ id }) => id === value).pipe(Option.map(options.onJump), Option.getOrUndefined))
                      .children(
                          h.option.attrs({ disabled: '', value: '' }).children('Select'),
                          options.entries.map((entry, index) =>
                              h.option
                                  .key(entry.id)
                                  .attr('value', entry.id)
                                  .children(`[${Labels.format.numeral(index + 1, options.entries.length)}] ${Labels.entryTitle(entry)}`),
                          ),
                      ),
              )
            : undefined,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkIndex };
