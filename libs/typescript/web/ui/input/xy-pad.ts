import { translate } from '@rasm/intl/translate';
import type { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Number } from 'effect';
import type { View } from 'effect/ui';
import { InputField } from '#/input/field';
import { Handles } from '#/input/handles';
import type { Localized } from '#/localized';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { start: (axis: string) => `${axis}, start`, end: (axis: string) => `${axis}, end` }, { ar: { start: (axis) => `${axis}، البداية`, end: (axis) => `${axis}، النهاية` }, fa: { start: (axis) => `${axis}، آغاز`, end: (axis) => `${axis}، پایان` } });

// --- [TYPES] ---------------------------------------------------------------------------

interface Axis {
    readonly label: string;
    readonly scale: NumericScale;
    readonly reversed?: boolean | undefined;
    readonly format?: ((value: number) => string) | undefined;
}

type Range = readonly [start: number, end: number];

interface PadOptions<Msg, R> {
    readonly x: Axis;
    readonly y: Axis;
    readonly children?: View.Input<Msg, R>;
}

type InputXyPad<Msg, R = never> =
    | (InputField<{ readonly x: number; readonly y: number }, Msg, R> & PadOptions<Msg, R> & { readonly region?: undefined })
    | (InputField<{ readonly x: Range; readonly y: Range }, Msg, R> & PadOptions<Msg, R> & { readonly region: true; readonly minStepsBetweenValues?: number | undefined });

// --- [OPERATIONS] ----------------------------------------------------------------------

const InputXyPad = <Msg, R = never>(h: Localized<Msg>, options: InputXyPad<Msg, R>): View.Content<Msg, R> => {
    const { x, y, region, children, value, key, disabled = false } = options;
    const text = texts(h.reads.locale);
    const createTrack = (axis: 'x' | 'y') => {
        const { scale, reversed = false } = options[axis];
        const { lowest, highest } = scale;
        const values = options.region === undefined ? [options.value?.[axis] ?? (lowest + highest) / 2] : (options.value?.[axis] ?? [lowest, highest]);
        return { scale, values, reversed, ...(options.region === true && { minimumDistance: (options.minStepsBetweenValues ?? 1) * scale.increment }) };
    };
    const axes = [
        ['inline', x],
        ['block', y],
    ] as const;
    return InputField<Msg, R>(h, { ...options, labelElement: 'legend', filled: value !== null }, (field) =>
        Handles(h, {
            ...(key !== undefined && { key }),
            props: { tracks: { inline: createTrack('x'), block: createTrack('y') }, disabled: disabled !== false },
            onEmit: (event) => {
                const report = event._tag === 'Committed' ? 'onCommit' : 'onUpdate';
                const point = ([left = 0, right = 0]: readonly number[], [bottom = 0, top = 0]: readonly number[]) => (options.region === undefined ? options[report]?.({ x: left, y: bottom }) : options[report]?.({ x: [left, right], y: [bottom, top] }));
                return 'values' in event ? point(event.values.inline, event.values.block) : undefined;
            },
            view: ({ root, input, handle, values, fractions: { inline, block } }) => {
                const inputs = axes.flatMap(([axis, { label, format }]) =>
                    values[axis].map((number, index) => field.member(input(h.input.key(`${axis}-${index}`).attrs({ 'data-visually-hidden': '', 'aria-label': region === undefined ? label : [text.start, text.end][index]?.(label), 'aria-valuetext': format?.(number) }), axis, index))),
                );
                const corners = block.flatMap((_block, blockIndex) => inline.map((_inline, inlineIndex) => handle(h.span.key(`${inlineIndex}-${blockIndex}`).class('part-InputXyPad-handle'), inlineIndex, blockIndex)));
                return field.group(h.div.key('group')).children(
                    root(h.div.class('part-InputXyPad-control'))
                        .style({ '--region-left': `${Number.ReducerMin.combineAll(inline)}`, '--region-right': `${1 - Number.ReducerMax.combineAll(inline)}`, '--region-top': `${1 - Number.ReducerMax.combineAll(block)}`, '--region-bottom': `${Number.ReducerMin.combineAll(block)}` })
                        .children(h.div.key('content').class('part-InputXyPad-content').children(children), region === undefined ? undefined : h.div.key('region').attrs({ class: 'part-InputXyPad-region', 'aria-hidden': 'true' }), corners, inputs),
                );
            },
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputXyPad };
