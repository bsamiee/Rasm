import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, Number, Order } from 'effect';
import { Button } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import type { Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { cancel: 'Cancel', cancelLabel: ({ label }: { readonly label: string }) => `Cancel ${label}` }, { ar: { cancel: 'إلغاء', cancelLabel: ({ label }) => `إلغاء ${label}` }, fa: { cancel: 'لغو', cancelLabel: ({ label }) => `لغو ${label}` } });

// --- [TYPES] ---------------------------------------------------------------------------

type Tone = StyleOptions['tone'];

interface Segment {
    readonly id: string;
    readonly label: string;
    readonly value: number;
    readonly tone?: Tone;
    readonly text?: string | undefined;
}

interface Options<Msg> extends StyleOptions {
    readonly label: string;
    readonly value: number | null | readonly Segment[];
    readonly maximum?: number | undefined;
    readonly role?: 'progressbar' | 'meter' | undefined;
    readonly presentation?: 'bar' | 'ring' | undefined;
    readonly labels?: 'stacked' | 'inline' | 'value' | 'hidden' | undefined;
    readonly text?: string | undefined;
    readonly status?: string | undefined;
    readonly thresholds?: readonly { readonly value: number; readonly tone: Tone }[] | undefined;
    readonly secondaryValues?: readonly Segment[] | undefined;
    readonly divisions?: number | undefined;
    readonly stale?: boolean | undefined;
    readonly cancel?: Msg | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSegments = (value: Options<never>['value']): value is readonly Segment[] => Array.isArray(value);

const toAmount = (value: number) => (globalThis.Number.isFinite(value) ? Math.max(0, value) : 0);

const toFraction = (value: number, limit: number) => (limit > 0 ? value / limit : 0);

const toRanges = (segments: readonly Segment[], limit: number, maximum: number) => {
    const [, ranges] = Array.mapAccum(segments, 0, (sum, segment) => {
        const next = sum + toAmount(segment.value);
        const toPercent = (amount: number) => Math.round(toFraction(amount, maximum) * 100);
        return [next, { ...segment, start: toFraction(sum, limit), end: toFraction(next, limit), fraction: (toPercent(next) - toPercent(sum)) / 100 }];
    });
    return ranges;
};

const FeedbackProgress = <Msg>(h: Localized<Msg>, options: Options<Msg>) => {
    const { label, value, presentation = 'bar', labels = 'stacked', status, thresholds = [], secondaryValues = [], divisions, stale = false, cancel, maximum: statedMaximum, role = isSegments(value) ? 'meter' : 'progressbar', text: statedText, tone: defaultTone = 'accent', ...styles } = options;
    const text = texts(h.reads.locale);
    const format = Format.of(h.reads.locale ?? text.locale);
    const segments = isSegments(value) ? value : [{ id: 'value', label, value: value ?? 0 }];
    const total = Number.sumAll(segments.map((segment) => toAmount(segment.value)));
    const maximum = statedMaximum ?? (isSegments(value) ? total : 1);
    const isDeterminate = isSegments(value) || (value !== null && globalThis.Number.isFinite(value));
    const fraction = toFraction(total, maximum);
    const isComplete = isDeterminate && fraction >= 1;
    const thresholdTone = Array.sortWith(thresholds, ({ value: start }) => start, Order.Number).findLast(({ value: start }) => isDeterminate && total >= start)?.tone;
    const tone = fraction > 1 ? 'danger' : (thresholdTone ?? defaultTone);
    const formatPercent = (part: number) => format.number(part, { style: 'percent', maximumFractionDigits: 0 });
    const valueRanges = toRanges(segments, Math.max(maximum, total), maximum);
    const secondaryRanges = secondaryValues.flatMap((secondary) => toRanges([secondary], maximum, maximum));
    const legendRanges = [...(isSegments(value) ? valueRanges : []), ...secondaryRanges];
    const ranges = [...valueRanges.map((range) => ({ ...range, part: 'fill' })), ...secondaryRanges.map((range) => ({ ...range, part: 'secondary' }))];
    const renderRing = () =>
        h.svg.attrs({ viewBox: '0 0 36 36', 'aria-hidden': 'true' }).children(
            h.el('circle').attrs({ class: 'part-FeedbackProgress-rail', cx: '18', cy: '18', r: '15', pathLength: '1' }),
            ranges.toReversed().map(({ id, part, end, tone: rangeTone }) =>
                h
                    .el('circle')
                    .key(`${part}-${id}`)
                    .attrs({ class: `part-FeedbackProgress-${part}`, 'data-tone': rangeTone, cx: '18', cy: '18', r: '15', pathLength: '1', style: `--end:${Math.min(1, end)}` }),
            ),
        );
    const renderBar = () =>
        ranges.map(({ id, part, start, end, tone: rangeTone }) =>
            h.div
                .key(`${part}-${id}`)
                .attrs({ class: `part-FeedbackProgress-${part}`, 'data-tone': rangeTone })
                .style({ '--start': `${start}`, '--end': `${Math.min(1, end)}` }),
        );
    const valueText = statedText ?? (isDeterminate ? formatPercent(fraction) : undefined);
    const isLabelHidden = labels === 'hidden' || labels === 'value';
    return decorate(h.div, 'FeedbackProgress', { ...styles, tone })
        .attrs({ 'data-presentation': presentation, 'data-labels': labels, 'data-stale': stale ? '' : undefined })
        .children(
            h.div.attrs({ class: 'part-FeedbackProgress-root', role, 'aria-label': label, 'aria-valuemin': '0', 'aria-valuemax': `${maximum}`, 'aria-valuenow': isDeterminate ? `${Math.min(total, maximum)}` : undefined, 'aria-valuetext': valueText }).children(
                h.span.attrs({ class: 'part-FeedbackProgress-label', 'data-visually-hidden': isLabelHidden ? '' : undefined }).children(label),
                labels === 'hidden' ? undefined : h.span.class('part-FeedbackProgress-value').children(valueText),
                h.div
                    .attrs({ class: 'part-FeedbackProgress-track', 'data-indeterminate': isDeterminate ? undefined : '' })
                    .style({ '--divisions': divisions === undefined ? undefined : `${divisions}` })
                    .children(presentation === 'ring' ? renderRing() : renderBar()),
            ),
            cancel === undefined ? undefined : Button(h, { element: decorate(h.button.attr('aria-label', text.cancelLabel({ label })), 'button', { size: 's', variant: 'ghost', tone: 'neutral' }), onPress: cancel }).children(text.cancel),
            legendRanges.length === 0
                ? undefined
                : h.ul.class('part-FeedbackProgress-legend').children(
                      legendRanges.map(({ id, label: itemLabel, text: itemText, tone: itemTone, fraction: roundedFraction }) =>
                          h.li
                              .key(id)
                              .attr('data-tone', itemTone)
                              .children(h.span.attrs({ class: 'part-FeedbackProgress-swatch', 'aria-hidden': 'true' }), h.span.children(itemLabel), h.span.class('part-FeedbackProgress-share').children(itemText ?? formatPercent(roundedFraction))),
                      ),
                  ),
            status === undefined ? undefined : decorate(h.p.attrs({ role: 'status', 'aria-live': role === 'progressbar' && !isComplete ? 'off' : undefined }), 'description').children(status),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FeedbackProgress };
