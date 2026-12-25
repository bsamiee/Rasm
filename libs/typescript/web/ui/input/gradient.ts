import { Color } from '@rasm/color/color';
import { GradientStops } from '@rasm/color/gradient-stops';
import { translate } from '@rasm/intl/translate';
import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { type Array, Option, Schema } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { decorate } from '#/decorate';
import { InputColor } from '#/input/color';
import { InputField } from '#/input/field';
import { Handles } from '#/input/handles';
import { LocaleProvider, type Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const positionScale = NumericScale.make({ minimum: 0, maximum: 1, step: 0.01 });

const defaultStops = GradientStops.make({
    stops: [
        { color: Color.black, position: 0 },
        { color: Color.white, position: 1 },
    ],
});

const texts = translate(
    'en',
    { stop: (order: { readonly position: string }) => `Stop ${order.position}`, color: 'Color of the stop', add: 'Add stop', remove: 'Remove stop', distribute: 'Space evenly' },
    { ar: { stop: ({ position }) => `نقطة ${position}`, color: 'لون النقطة', add: 'إضافة نقطة', remove: 'إزالة النقطة', distribute: 'توزيع متساوٍ' }, fa: { stop: ({ position }) => `ایست ${position}`, color: 'رنگ ایست', add: 'افزودن ایست', remove: 'حذف ایست', distribute: 'فاصلهٔ برابر' } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ value: Schema.NullOr(GradientStops), opacity: Schema.Boolean, gamuts: Schema.NonEmptyArray(Color.Gamut), disabled: Schema.Boolean });

const Positions = Schema.Array(Schema.Finite);

const Message = UiSchema.TaggedEnum({ StopsMoved: { positions: Positions }, StopsCommitted: { positions: Positions }, StopFocused: { index: Schema.Int }, StopInserted: { position: Schema.Finite }, StopAdded: {}, StopRemoved: {}, StopsDistributed: {}, ColorChanged: { color: Color, isCommitted: Schema.Boolean } });

const Events = UiSchema.TaggedEnum({ Updated: { value: GradientStops }, Committed: { value: GradientStops } });

interface InputGradient<Msg, R = never> extends InputField<GradientStops, Msg, R> {
    readonly opacity?: boolean | undefined;
    readonly gamuts?: Array.NonEmptyReadonlyArray<typeof Color.Gamut.Type> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sortedIndex = ({ stops }: GradientStops, index: number) => {
    const { position = 0 } = stops[index] ?? {};
    return stops.filter((stop, candidate) => stop.position < position || (stop.position === position && candidate < index)).length;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Editor = Html.component({ name: 'InputGradient', props: Props, model: Schema.Struct({ selectedIndex: Schema.Int, draftStops: Schema.Option(GradientStops) }), message: Message, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } }, restore: false }).make({
    init: () => ({ selectedIndex: 0, draftStops: Option.none() }),
    update: ($, message) => {
        const value = $.props.value?.toSorted() ?? defaultStops;
        const { draftStops } = $.model;
        const current = Option.getOrElse(draftStops, () => value);
        const selectedIndex = Math.min($.model.selectedIndex, current.stops.length - 1);
        const withPositions = (positions: readonly number[]) => current.withStops(current.stops.map((stop, index) => ({ ...stop, position: positions[index] ?? stop.position })));
        const commit = (next: GradientStops, index: number) => $.evolve({ selectedIndex: index, draftStops: Option.none() }).emit(Events.Updated({ value: next }), Events.Committed({ value: next }));
        const insert = (position: number) => {
            const next = value.insert(position);
            return commit(
                next,
                Math.max(
                    next.stops.findLastIndex((stop) => stop.position === position),
                    0,
                ),
            );
        };
        return Message.match(message, {
            StopsMoved: ({ positions }) => {
                const next = withPositions(positions);
                return $.evolve({ draftStops: Option.some(next) }).emit(Events.Updated({ value: next.toSorted() }));
            },
            StopsCommitted: ({ positions }) => {
                const next = withPositions(positions);
                return $.evolve({ selectedIndex: sortedIndex(next, selectedIndex), draftStops: Option.none() }).emit(Events.Committed({ value: next.toSorted() }));
            },
            StopFocused: ({ index }) => $.evolve({ selectedIndex: index }),
            StopInserted: ({ position }) => insert(position),
            StopAdded: () => insert(value.widestGapCenter()),
            StopRemoved: () => (value.stops.length > 2 ? commit(value.remove(selectedIndex), Math.min(selectedIndex, value.stops.length - 2)) : $.model),
            StopsDistributed: () => commit(value.distribute(), selectedIndex),
            ColorChanged: ({ color, isCommitted }) => {
                const next = value.withStops(value.stops.map((stop, index) => (index === selectedIndex ? { ...stop, color } : stop)));
                return $.set($.model).emit(isCommitted ? Events.Committed({ value: next }) : Events.Updated({ value: next }));
            },
        });
    },
    view: (h, { selectedIndex: requestedIndex, draftStops }) => {
        const { opacity, gamuts, disabled } = h.props;
        const text = texts(h.reads.locale);
        const { position: formatPosition } = LocaleProvider.text(h.reads.locale);
        const value = Option.getOrElse(draftStops, () => h.props.value?.toSorted() ?? defaultStops);
        const count = value.stops.length;
        const selectedIndex = Math.min(requestedIndex, count - 1);
        const drawButton = (label: string, message: typeof Message.Type, isDisabled = disabled) => decorate(h.button.key(label), 'button', { size: 's' }).attr('type', 'button').disabled(isDisabled).on('click', message).children(label);
        return h.div.class('part-InputGradient-editor').children(
            Handles(h, {
                key: 'stops',
                props: { tracks: { inline: { scale: positionScale, values: value.stops.map(({ position }) => position) } }, disabled, trackPress: 'insert', activeIndex: selectedIndex },
                onEmit: {
                    Updated: ({ values }) => Message.StopsMoved({ positions: values.inline }),
                    Committed: ({ values }) => Message.StopsCommitted({ positions: values.inline }),
                    Reverted: ({ values }) => Message.StopsMoved({ positions: values.inline }),
                    Focused: ({ index }) => Message.StopFocused({ index }),
                    Inserted: ({ fraction }) => Message.StopInserted({ position: fraction }),
                    RemoveRequested: () => Message.StopRemoved(),
                },
                view: ({ root, handle, input, values }) =>
                    root(h.div.attrs({ class: 'part-InputGradient-track', dir: 'ltr' }))
                        .style({ '--gradient': value.toCss() })
                        .children(
                            h.div.key('bar').attrs({ class: 'part-InputGradient-bar', 'aria-hidden': 'true' }),
                            value.stops.map(({ color }, index) =>
                                handle(h.span.key(`stop-${index}`), index)
                                    .attrs({ class: 'part-InputGradient-stop', 'data-selected': index === selectedIndex ? '' : undefined })
                                    .style({ '--swatch': color.toCss() }),
                            ),
                            value.stops.map((_, index) => input(h.input.key(`input-${index}`).attrs({ 'data-visually-hidden': '', 'aria-label': text.stop({ position: formatPosition({ position: index + 1, count }) }), 'aria-valuetext': `${Math.round((values.inline[index] ?? 0) * 100)}%` }), 'inline', index)),
                        ),
            }),
            h.div
                .key('actions')
                .class('part-InputGradient-actions')
                .children(drawButton(text.add, Message.StopAdded()), drawButton(text.distribute, Message.StopsDistributed(), disabled || count < 3), drawButton(text.remove, Message.StopRemoved(), disabled || count < 3)),
            InputColor(h, { key: 'color', label: text.color, value: value.stops[selectedIndex]?.color ?? null, opacity, gamuts, disabled, onUpdate: (color) => Message.ColorChanged({ color, isCommitted: false }), onCommit: (color) => Message.ColorChanged({ color, isCommitted: true }) }),
        );
    },
});

const InputGradient = <Msg, R = never>(h: Localized<Msg>, options: InputGradient<Msg, R>): View.Content<Msg, R> => {
    const { key, value, opacity = false, gamuts = ['sRGB'], disabled = false, onUpdate, onCommit } = options;
    return InputField<Msg, R>(h, { ...options, labelElement: 'legend', filled: value !== null }, (field) =>
        field.group(h.div.key('group')).children(Editor(h, { ...(key !== undefined && { key }), props: { value, opacity, gamuts, disabled: disabled !== false }, onEmit: { Updated: ({ value: next }) => onUpdate?.(next), Committed: ({ value: next }) => onCommit?.(next) } })),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputGradient };
