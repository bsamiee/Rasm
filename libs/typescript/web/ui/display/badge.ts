import { Format } from '@rasm/intl/format';
import { decorate, type StyleOptions } from '#/decorate';
import type { Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const english = new Intl.Locale('en');

// --- [TYPES] ---------------------------------------------------------------------------

interface Count {
    readonly count: number;
    readonly maximum?: number | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatCount = ({ count, maximum = 99 }: Count, locale = english): string => {
    const format = Format.of(locale);
    return count > maximum ? `${format.number(maximum)}+` : format.number(count);
};

const Badge = Object.assign(
    <Msg>(h: Localized<Msg>, { count, maximum, formatLabel, ...styleOptions }: StyleOptions & Count & { readonly formatLabel: (count: number) => string }) =>
        decorate(h.span, 'badge', styleOptions).children(h.span.attr('aria-hidden', 'true').children(formatCount({ count, maximum }, h.reads.locale)), h.span.attr('data-visually-hidden', '').children(formatLabel(count))),
    { formatCount },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Badge };
