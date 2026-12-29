import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, Match, Number, Predicate } from 'effect';
import type { Html } from 'effect/ui/html';
import { Localized } from '#/localized';
import { Part } from '#/part';

// --- [TYPES] ---------------------------------------------------------------------------

type Button<Msg> = ReturnType<Html.H<Msg>['button']['attr']>;

type PageAction<Msg> = { readonly href: (page: number) => string } | { readonly onPage: (page: number) => Msg } | { readonly part: (button: Button<Msg>, page: number) => Button<Msg> };

type Pagination<Msg> = PageAction<Msg> & { readonly page: number; readonly size: number; readonly total: number; readonly label?: string | undefined; readonly presentation?: 'numbers' | 'dots' | undefined; readonly siblings?: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    { pages: 'Pages', previous: 'Previous page', next: 'Next page', page: (page: number, format: Format) => `Page ${format.number(page)}` },
    { ar: { pages: 'الصفحات', previous: 'الصفحة السابقة', next: 'الصفحة التالية', page: (page, format) => `الصفحة ${format.number(page)}` }, fa: { pages: 'صفحه‌ها', previous: 'صفحه قبلی', next: 'صفحه بعدی', page: (page, format) => `صفحه ${format.number(page)}` } },
);

const Pagination = <Msg>(h: Localized<Msg>, { page, size, total, label, presentation = 'numbers', siblings = 1, ...action }: Pagination<Msg>) => {
    const pageCount = Number.max(1, Math.ceil(total / size));
    const range = { minimum: 1, maximum: pageCount };
    const currentPage = Number.clamp(page, range);
    const isPage = Number.between(range);
    const radius = Math.max(0, Math.floor(siblings)) + 2;
    const count = Math.min(pageCount, 2 * radius + 1);
    const start = Number.clamp(currentPage - radius, { minimum: 1, maximum: pageCount - count + 1 });
    const end = start + count - 1;
    const pages = Array.range(start, end);
    const targets = presentation === 'dots' || count === pageCount ? pages : [1, start === 1 ? 2 : null, ...pages.slice(2, -2), end === pageCount ? pageCount - 1 : null, pageCount];
    const messages = texts(h.reads.locale);
    const format = Format.of(h.reads.locale ?? messages.locale);
    const button = h.button.attr('type', 'button');
    const { disabled, createControl } = Match.value<PageAction<Msg>>(action).pipe(
        Match.when({ href: Predicate.isFunction }, ({ href }) => ({ disabled: h.a.attr('role', 'link'), createControl: (target: number) => h.a.attr('href', href(target)) })),
        Match.when({ part: Predicate.isFunction }, ({ part }) => ({ disabled: button, createControl: (target: number) => part(button, target) })),
        Match.orElse(({ onPage }) => ({ disabled: button, createControl: (target: number) => button.on('click', () => onPage(target)) })),
    );
    const drawControl = (name: 'previous' | 'next' | 'page', target: number, controlLabel: string) =>
        Part((isPage(target) ? createControl(target) : disabled.attr('aria-disabled', 'true')).class(`part-Pagination-${name}`), 'button', { variant: 'ghost', shape: 'square' }).children(
            h.span.attr('data-visually-hidden', '').children(controlLabel),
            name === 'page' && presentation === 'numbers' ? h.span.attr('aria-hidden', 'true').children(format.number(target)) : undefined,
        );
    return h.nav
        .attrs({ class: 'part-Pagination-root', 'aria-label': label ?? messages.pages, 'data-presentation': presentation, hidden: pageCount === 1 ? '' : undefined })
        .style({ '--digits': `${format.number(pageCount).length}` })
        .children(
            h.ol.class('part-Pagination-list').children(
                h.li.key('previous').children(drawControl('previous', currentPage - 1, messages.previous)),
                targets.map((target, index) =>
                    target === null ? h.li.key(`ellipsis-${index}`).attrs({ class: 'part-Pagination-ellipsis', 'aria-hidden': 'true' }).children('…') : h.li.key(`${target}`).children(drawControl('page', target, messages.page(target)).attr('aria-current', target === currentPage ? 'page' : undefined)),
                ),
                h.li
                    .key('position')
                    .class('part-Pagination-position')
                    .children(Localized.text(h.reads.locale).position({ position: currentPage, count: pageCount })),
                h.li.key('next').children(drawControl('next', currentPage + 1, messages.next)),
            ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pagination };
