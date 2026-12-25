import type { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Array, Number, Option, UndefinedOr } from 'effect';
import type { View } from 'effect/ui';
import { InputField } from '#/input/field';
import { Handles } from '#/input/handles';
import { LocaleProvider, type Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const TICK_SPACING = 10;

// --- [TYPES] ---------------------------------------------------------------------------

interface SliderOptions {
    readonly scale: NumericScale;
    readonly axis?: 'inline' | 'block' | undefined;
    readonly format?: ((value: number) => string) | undefined;
}

interface TrackOptions extends SliderOptions {
    readonly presentation?: 'track' | undefined;
    readonly marks?: 'steps' | readonly { readonly value: number; readonly label?: string | undefined }[] | undefined;
}

type InputSlider<Msg, R = never> =
    | (InputField<number, Msg, R> & TrackOptions & { readonly fillOrigin?: number | undefined; readonly range?: undefined })
    | (InputField<number, Msg, R> & SliderOptions & { readonly presentation: 'ruler'; readonly majorTickEvery?: number | undefined; readonly range?: undefined })
    | (InputField<number, Msg, R> & Omit<SliderOptions, 'axis'> & { readonly presentation: 'stars'; readonly axis?: undefined; readonly range?: undefined })
    | (InputField<readonly [start: number, end: number], Msg, R> & TrackOptions & { readonly range: true; readonly thumbs: readonly [start: string, end: string]; readonly minStepsBetweenValues?: number | undefined });

// --- [OPERATIONS] ----------------------------------------------------------------------

const createReport = <Msg, R>(options: InputSlider<Msg, R>, event: 'onUpdate' | 'onCommit'): ((values: readonly number[]) => Msg | undefined) => (options.range === undefined ? ([value = 0]) => options[event]?.(value) : ([start = 0, end = start]) => options[event]?.([start, end]));

const InputSlider = <Msg, R = never>(h: Localized<Msg>, options: InputSlider<Msg, R>): View.Content<Msg, R> => {
    const { scale, axis = 'inline', presentation = 'track', value, key, disabled = false } = options;
    const thumbs = options.range === undefined ? undefined : options.thumbs;
    const { position } = LocaleProvider.text(h.reads.locale);
    const origin = ('fillOrigin' in options ? options.fillOrigin : undefined) ?? scale.minimum ?? 0;
    const emptyValues = thumbs === undefined ? [origin] : [scale.lowest, scale.highest];
    const values = value === null ? emptyValues : Array.ensure(value);
    const format = options.format ?? (presentation === 'stars' ? (stars: number) => position({ position: stars, count: scale.highest }) : undefined);
    const minimumDistance = UndefinedOr.map(thumbs, () => ('minStepsBetweenValues' in options ? (options.minStepsBetweenValues ?? 0) : 0) * scale.increment);
    const getFraction = (number: number) => Option.getOrElse(scale.fraction(number), () => 0);
    const marks = 'marks' in options ? options.marks : undefined;
    const drawMarks = () =>
        (marks === 'steps' ? scale.ticks(globalThis.Number.POSITIVE_INFINITY).map((tick) => ({ value: tick, label: undefined })) : (marks ?? [])).map((mark) =>
            h.span
                .key(`mark-${mark.value}`)
                .attrs({ class: 'part-InputSlider-mark', 'aria-hidden': 'true' })
                .style({ '--mark': `${getFraction(mark.value)}` })
                .children(mark.label),
        );
    const drawStars = (stars: number) =>
        Array.makeBy(Math.ceil(scale.highest), (index) =>
            h.span
                .key(`star-${index}`)
                .attrs({ class: 'part-InputSlider-star', 'aria-hidden': 'true' })
                .style({ '--star-fill': `${Number.clamp(stars - index, { minimum: 0, maximum: 1 })}` }),
        );
    const toTicks = (number: number | undefined) => UndefinedOr.map(number, (defined) => `${defined / scale.increment}`);
    return InputField<Msg, R>(h, { ...options, labelElement: thumbs === undefined ? 'label' : 'legend', filled: value !== null }, (field) =>
        Handles(h, {
            ...(key !== undefined && { key }),
            props: { tracks: { [axis]: { scale, values, ...(minimumDistance !== undefined && { minimumDistance }) } }, disabled: disabled !== false, trackPress: presentation === 'stars' ? 'round-up' : 'nearest', ...(presentation === 'ruler' && { tickSpacing: TICK_SPACING }) },
            onEmit: {
                Updated: (event) => createReport(options, 'onUpdate')(event.values[axis]),
                Committed: (event) => createReport(options, 'onCommit')(event.values[axis]),
                Reverted: (event) => createReport(options, 'onUpdate')(event.values[axis]),
                Focused: () => undefined,
                Inserted: () => undefined,
                RemoveRequested: () => undefined,
            },
            view: ({ root, input, handle, fractions, values: currentValues }) => {
                const numbers = currentValues[axis];
                const [first = 0, second = 1] = fractions[axis];
                const [start, end] = thumbs === undefined ? [getFraction(origin), first] : [first, second];
                const inputs = numbers.map((number, index) => {
                    const element = input(h.input.key(`input-${index}`).attrs({ 'data-visually-hidden': '', 'aria-label': thumbs?.[index], 'aria-valuetext': format?.(number) }), axis, index);
                    return thumbs === undefined ? field.control(element) : field.member(element);
                });
                const drawTrack = () => [
                    h.span.key('track').class('part-InputSlider-track').children(h.span.class('part-InputSlider-range')),
                    ...drawMarks(),
                    ...numbers.map((_, index) => handle(h.span.key(`thumb-${index}`).class('part-InputSlider-thumb'), axis === 'inline' ? index : undefined, axis === 'block' ? index : undefined)),
                ];
                const control = root(h.div.key('control').class('part-InputSlider-control'))
                    .attrs({ 'data-presentation': presentation, 'data-empty': value === null ? '' : undefined, 'data-bounded': scale.minimum !== undefined && scale.maximum !== undefined ? '' : undefined })
                    .style({
                        '--range-start': `${Math.min(start, end)}`,
                        '--range-end': `${Math.max(start, end)}`,
                        '--ruler-value': toTicks(numbers[0]),
                        '--ruler-minimum': toTicks(scale.minimum),
                        '--ruler-maximum': toTicks(scale.maximum),
                        '--ruler-spacing': `${TICK_SPACING}px`,
                        '--ruler-major': `${('majorTickEvery' in options ? options.majorTickEvery : undefined) ?? 5}`,
                    })
                    .children(...{ track: drawTrack, ruler: () => ['ticks', 'needle'].map((part) => h.span.key(part).attrs({ class: `part-InputSlider-${part}`, 'aria-hidden': 'true' })), stars: () => drawStars(value === null ? 0 : (numbers[0] ?? 0)) }[presentation](), ...inputs);
                return thumbs === undefined ? control : field.group(h.div.key('group')).children(control);
            },
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputSlider };
