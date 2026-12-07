import { Array, Option } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Labels } from '#/media/labels';
import type { Entry } from '#/model/portfolio';
import { SiteNavigation } from '#/site/navigation';

// --- [OPERATIONS] ----------------------------------------------------------------------

const WorkIndexView = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entries: readonly Entry[];
        readonly active: Entry['id'] | null;
        readonly onJump: (entry: Entry) => Msg;
    },
) =>
    h.nav
        .class('work-index')
        .attr('aria-label', 'Work index')
        .children(
            h.a.class('eyebrow').attr('href', SiteNavigation.workAnchor.href).children('Index'),
            h.div.class('index-list').children(
                Array.match(options.entries, {
                    onEmpty: () => h.a.class('index-link').attr('href', SiteNavigation.workAnchor.href).children(h.span('Selected work')),
                    onNonEmpty: (listed) =>
                        listed.map((entry) =>
                            h.a
                                .key(entry.id)
                                .class('index-link', 'ordinal')
                                .attrs({
                                    href: SiteNavigation.entryHref(entry),
                                    'aria-current': options.active === entry.id ? 'location' : undefined,
                                })
                                .on('click', ({ meta, ctrl, shift, alt, button }) => (!(meta || ctrl || shift || alt) && button === 0 ? options.onJump(entry) : undefined), { preventDefault: true })
                                .children(h.span(Labels.entryTitle(entry))),
                        ),
                }),
            ),
        );

const StickyBar = <Msg, R = never>(
    h: Html.H<Msg>,
    options: {
        readonly entries: readonly Entry[];
        readonly active: Entry['id'] | null;
        readonly compact: boolean;
        readonly onJump: (entry: Entry) => Msg;
        readonly children?: View.Content<Msg, R> | undefined;
    },
) =>
    h.div.class('sticky-bar').children(
        options.children,
        options.compact && options.entries.length > 0
            ? h.nav.attr('aria-label', 'Work index').children(
                  h.label(
                      h.span.class('eyebrow').children('Index'),
                      h.select
                          .class('control')
                          .value(options.active ?? '')
                          .on('change', ({ value }) => Array.findFirst(options.entries, ({ id }) => id === value).pipe(Option.map(options.onJump), Option.getOrUndefined))
                          .children(
                              h.option.attrs({ disabled: '', value: '' }).children('Select work'),
                              options.entries.map((entry, index) =>
                                  h.option
                                      .key(entry.id)
                                      .attr('value', entry.id)
                                      .children(`[${Labels.format.numeral(index + 1, options.entries.length)}] ${Labels.entryTitle(entry)}`),
                              ),
                          ),
                  ),
              )
            : undefined,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const WorkIndex = Object.assign(WorkIndexView, { StickyBar });

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkIndex };
