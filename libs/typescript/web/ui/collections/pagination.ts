import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, Match, Number, Predicate } from 'effect';
import type { Html } from 'effect/ui/html';
import { decorate } from '#/decorate';
import { type Localized, LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const siblingCount = 1;

const itemCount = 2 * siblingCount + 5;

// --- [TYPES] ---------------------------------------------------------------------------

type Button<Msg> = ReturnType<Html.H<Msg>['button']['attr']>;

type PageAction<Msg> = { readonly href: (page: number) => string } | { readonly onPage: (page: number) => Msg } | { readonly part: (button: Button<Msg>, page: number) => Button<Msg> };

type Pagination<Msg> = PageAction<Msg> & { readonly page: number; readonly size: number; readonly total: number; readonly label?: string | undefined; readonly presentation?: 'numbers' | 'dots' | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    { pages: 'Pages', previous: 'Previous page', next: 'Next page', page: (page: number, format: Format) => `Page ${format.number(page)}` },
    { ar: { pages: 'الصفحات', previous: 'الصفحة السابقة', next: 'الصفحة التالية', page: (page, format) => `الصفحة ${format.number(page)}` }, fa: { pages: 'صفحه‌ها', previous: 'صفحه قبلی', next: 'صفحه بعدی', page: (page, format) => `صفحه ${format.number(page)}` } },
);

const listPages = {
    numbers: (page: number, pageCount: number): readonly (number | null)[] => {
        const start = Number.clamp(page - siblingCount, { minimum: 3, maximum: pageCount - 2 * siblingCount - 2 });
        const end = start + 2 * siblingCount;
        return pageCount <= itemCount ? Array.range(1, pageCount) : [1, start === 3 ? 2 : null, ...Array.range(start, end), end === pageCount - 2 ? pageCount - 1 : null, pageCount];
    },
    dots: (page: number, pageCount: number): readonly (number | null)[] => {
        const start = Number.clamp(page - Math.floor(itemCount / 2), { minimum: 1, maximum: Number.max(1, pageCount - itemCount + 1) });
        return Array.range(start, Number.min(pageCount, start + itemCount - 1));
    },
};

const Pagination = <Msg>(h: Localized<Msg>, { page, size, total, label, presentation = 'numbers', ...action }: Pagination<Msg>) => {
    const pageCount = Number.max(1, Math.ceil(total / size));
    const currentPage = Number.clamp(page, { minimum: 1, maximum: pageCount });
    const isPage = Number.between({ minimum: 1, maximum: pageCount });
    const messages = texts(h.reads.locale);
    const format = Format.of(h.reads.locale ?? messages.locale);
    const button = h.button.attr('type', 'button');
    const { disabled, createControl } = Match.value<PageAction<Msg>>(action).pipe(
        Match.when({ href: Predicate.isFunction }, ({ href }) => ({ disabled: h.a.attr('role', 'link'), createControl: (target: number) => h.a.attr('href', href(target)) })),
        Match.when({ part: Predicate.isFunction }, ({ part }) => ({ disabled: button, createControl: (target: number) => part(button, target) })),
        Match.orElse(({ onPage }) => ({ disabled: button, createControl: (target: number) => button.on('click', () => onPage(target)) })),
    );
    const drawControl = (name: 'previous' | 'next' | 'page', target: number, controlLabel: string) =>
        decorate((isPage(target) ? createControl(target) : disabled.attr('aria-disabled', 'true')).class(`part-Pagination-${name}`), 'button', { variant: 'ghost', shape: 'square' }).children(
            h.span.attr('data-visually-hidden', '').children(controlLabel),
            name === 'page' && presentation === 'numbers' ? h.span.attr('aria-hidden', 'true').children(format.number(target)) : undefined,
        );
    return h.nav
        .attrs({ class: 'part-Pagination-root', 'aria-label': label ?? messages.pages, 'data-presentation': presentation, hidden: pageCount === 1 ? '' : undefined })
        .style({ '--digits': `${format.number(pageCount).length}` })
        .children(
            h.ol.class('part-Pagination-list').children(
                h.li.key('previous').children(drawControl('previous', currentPage - 1, messages.previous)),
                listPages[presentation](currentPage, pageCount).map((target, index) =>
                    target === null ? h.li.key(`ellipsis-${index}`).attrs({ class: 'part-Pagination-ellipsis', 'aria-hidden': 'true' }).children('…') : h.li.key(`${target}`).children(drawControl('page', target, messages.page(target)).attr('aria-current', target === currentPage ? 'page' : undefined)),
                ),
                h.li
                    .key('position')
                    .class('part-Pagination-position')
                    .children(LocaleProvider.text(h.reads.locale).position({ position: currentPage, count: pageCount })),
                h.li.key('next').children(drawControl('next', currentPage + 1, messages.next)),
            ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pagination };
