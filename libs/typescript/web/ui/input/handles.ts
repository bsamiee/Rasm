import { Move } from '@rasm/web-interaction/pointer/move';
import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Scrub } from '@rasm/web-interaction/scrubbing/scrub';
import { Equal, Number, Option, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Command, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { DirectionProvider } from 'effect/ui/kit';

// --- [VALUES] --------------------------------------------------------------------------

const pageSteps = 10;

const arrowSteps: Record.ReadonlyRecord<string, readonly [axis: typeof Axis.Type, steps: number]> = { ArrowRight: ['inline', 1], ArrowLeft: ['inline', -1], ArrowUp: ['block', 1], ArrowDown: ['block', -1], PageUp: ['block', pageSteps], PageDown: ['block', -pageSteps] };

const InputRef = Html.ref('HandlesInput', 'input');

// --- [TYPES] ---------------------------------------------------------------------------

const Axis = Schema.Literals(['inline', 'block']);

const Track = Schema.Struct({ scale: NumericScale, values: Schema.Array(Schema.Finite), minimumDistance: Schema.optionalKey(Schema.Finite), reversed: Schema.optionalKey(Schema.Boolean) });

const Tracks = Schema.Struct({ inline: Schema.optionalKey(Track), block: Schema.optionalKey(Track) });

const Values = Schema.Struct({ inline: Schema.Array(Schema.Finite), block: Schema.Array(Schema.Finite) });

const Fractions = Schema.Struct({ inline: Schema.Finite, block: Schema.Finite });

const Grip = Schema.Struct({ indexes: Schema.Array(Schema.Int), offset: Schema.Finite });

const Edit = Schema.Struct({ source: Schema.Literals(['pointer', 'keyboard']), initialValues: Values, values: Values, grips: Schema.Struct({ inline: Grip, block: Grip }) });

const Message = UiSchema.TaggedEnum({
    Pressed: { pointer: Fractions, handleRadius: Fractions },
    Dragged: { pointer: Fractions },
    Released: {},
    Cancelled: {},
    Scrubbed: { value: Schema.Finite },
    Stepped: { axis: Axis, index: Schema.Int, value: Schema.Finite },
    KeyReleased: {},
    Focused: { axis: Axis, index: Schema.Int },
    Blurred: {},
    ActiveIndexChanged: { index: Schema.Int },
    DeletePressed: { index: Schema.Int },
});

const Events = UiSchema.TaggedEnum({ Updated: { values: Values }, Committed: { values: Values }, Reverted: { values: Values }, Focused: { index: Schema.Int }, Inserted: { fraction: Schema.Finite }, RemoveRequested: { index: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const mapAxes = <A>(read: (axis: typeof Axis.Type) => A) => ({ inline: read('inline'), block: read('block') });

const getValues = (tracks: typeof Tracks.Type): typeof Values.Type => mapAxes((axis) => tracks[axis]?.values ?? []);

const getFraction = ({ scale, reversed = false }: typeof Track.Type, value: number): number => {
    const fraction = Option.getOrElse(scale.fraction(value), () => 0.5);
    return reversed ? 1 - fraction : fraction;
};

const Pointer = Mount.makeStream('HandlesPointer', { args: Move.Args }, (node: HTMLElement, args, changes) =>
    Stream.map(Move.stream(node, args, changes), (event) => {
        const { clientWidth, clientHeight } = node;
        const handle = node.querySelector<HTMLElement>('[data-handle]');
        const getPointer = ({ local }: { readonly local: { readonly x: number; readonly y: number } }) => ({ inline: (node.matches(':dir(rtl)') ? clientWidth - local.x : local.x) / Number.max(clientWidth, 1), block: 1 - local.y / Number.max(clientHeight, 1) });
        const handleRadius = { inline: (handle?.offsetWidth ?? 0) / 2 / Number.max(clientWidth, 1), block: (handle?.offsetHeight ?? 0) / 2 / Number.max(clientHeight, 1) };
        return Move.Event.matchOrElse(event, { Started: (sample) => Message.Pressed({ pointer: getPointer(sample), handleRadius }), Moved: (sample) => Message.Dragged({ pointer: getPointer(sample) }), Ended: () => Message.Released(), Cancelled: () => Message.Cancelled() }, () => Message.KeyReleased());
    }),
);

const nearestHandle = (track: typeof Track.Type, pointer: number, radius: number) => {
    const fractions = track.values.map((value) => getFraction(track, value));
    const distances = fractions.map((fraction) => Math.abs(fraction - pointer));
    const distance = Number.ReducerMin.combineAll(distances);
    const index = distances.reduce((nearest, candidate, position) => (candidate === distance && (nearest < 0 || pointer >= (fractions[position] ?? 0)) ? position : nearest), -1);
    return { index, isHit: distance <= radius, isInside: fractions.length > 1 && pointer > Number.ReducerMin.combineAll(fractions) && pointer < Number.ReducerMax.combineAll(fractions), fraction: fractions[index] ?? pointer, firstFraction: fractions[0] ?? pointer };
};

const gripsAt = (tracks: typeof Tracks.Type, pointer: typeof Fractions.Type, handleRadius: typeof Fractions.Type): (typeof Edit.Type)['grips'] => {
    const nearest = mapAxes((axis) => UndefinedOr.map(tracks[axis], (track) => nearestHandle(track, pointer[axis], handleRadius[axis])));
    const isBetween = mapAxes((axis) => nearest[axis]?.isInside === true && !nearest[axis].isHit);
    const isArea = nearest.inline !== undefined && nearest.block !== undefined;
    return mapAxes((axis) => {
        const { index = 0, isHit = false, fraction = 0, firstFraction = 0 } = nearest[axis] ?? {};
        const all = { indexes: getValues(tracks)[axis].map((_, position) => position), offset: pointer[axis] - firstFraction };
        const single = { indexes: nearest[axis] === undefined || (isArea && isBetween[axis]) ? [] : [index], offset: isHit ? pointer[axis] - fraction : 0 };
        return isBetween.inline && isBetween.block ? all : single;
    });
};

const moveValues = ({ scale, minimumDistance }: typeof Track.Type, values: readonly number[], indexes: readonly number[], target: number, initial?: number): readonly number[] => {
    const firstIndex = indexes[0] ?? 0;
    const lastIndex = indexes.at(-1) ?? firstIndex;
    const first = values[firstIndex] ?? target;
    const span = (values[lastIndex] ?? first) - first;
    const [previous, next] = minimumDistance === undefined ? [] : [values[firstIndex - 1], values[lastIndex + 1]];
    const distance = minimumDistance ?? 0;
    const minimum = previous === undefined ? scale.lowest : previous + distance;
    const maximum = (next === undefined ? scale.highest : next - distance) - span;
    const snapped = scale.snap(target, target < first ? -1 : 1);
    const movedValue = Number.clamp(initial !== undefined && snapped === scale.snap(initial) ? initial : snapped, { minimum, maximum: Number.max(minimum, maximum) });
    return values.map((value, index) => (indexes.includes(index) ? movedValue + (index === firstIndex ? 0 : value - first) : value));
};

const dragValues = (tracks: typeof Tracks.Type, { grips, values, initialValues }: Omit<typeof Edit.Type, 'source'>, pointer: typeof Fractions.Type, roundsUp: boolean): typeof Values.Type =>
    mapAxes((axis) => {
        const track = tracks[axis];
        const { indexes, offset } = grips[axis];
        const fraction = pointer[axis] - offset;
        const target = ({ scale, reversed = false }: typeof Track.Type) => scale.lowest + (reversed ? 1 - fraction : fraction) * (scale.highest - scale.lowest) + (roundsUp ? scale.increment / 2 : 0);
        return track === undefined || indexes.length === 0 ? values[axis] : moveValues(track, values[axis], indexes, target(track), initialValues[axis][indexes[0] ?? 0]);
    });

const focusInput = (axis: typeof Axis.Type, index: number) => HtmlCommand.Focus.make({ ref: InputRef.at(`${axis}-${index}`), options: { preventScroll: true } }).pipe(Command.asNoop);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Handles = Html.component({
    name: 'Handles',
    props: Schema.Struct({ tracks: Tracks, disabled: Schema.optionalKey(Schema.Boolean), trackPress: Schema.optionalKey(Schema.Literals(['nearest', 'round-up', 'insert'])), tickSpacing: Schema.optionalKey(Schema.Finite), activeIndex: Schema.optionalKey(Schema.Int) }),
    model: Schema.Struct({ edit: Schema.Option(Edit), focused: Schema.Option(Schema.Struct({ axis: Axis, index: Schema.Int })) }),
    message: Message,
    events: Events,
    reads: { direction: { provider: DirectionProvider, optional: true } },
    restore: false,
}).make({
    init: () => ({ edit: Option.none(), focused: Option.none() }),
    onPropsChange: ({ activeIndex }, previous) => (activeIndex === undefined || activeIndex === previous.activeIndex ? undefined : Message.ActiveIndexChanged({ index: activeIndex })),
    update: ($, message) => {
        const { tracks, trackPress = 'nearest' } = $.props;
        const { edit, focused } = $.model;
        const values = Option.match(edit, { onNone: () => getValues(tracks), onSome: Struct.get('values') });
        const update = (current: Omit<typeof Edit.Type, 'values'>, next: typeof Values.Type) => $.evolve({ edit: Option.some({ ...current, values: next }) }).emit(...(Equal.equals(next, values) ? [] : [Events.Updated({ values: next })]));
        const step = (axis: typeof Axis.Type, index: number, value: number) => {
            const current = Option.getOrElse(edit, () => ({ source: 'keyboard' as const, initialValues: values, grips: mapAxes(() => ({ indexes: [], offset: 0 })) }));
            return UndefinedOr.match(tracks[axis], { onUndefined: () => $.model, onDefined: (track) => update(current, { ...values, [axis]: moveValues(track, values[axis], [index], value) }) });
        };
        const commit = (current: Option.Option<typeof Edit.Type>, next: Partial<typeof $.model> = {}) =>
            Option.match(current, { onNone: () => $.evolve(next), onSome: ({ initialValues }) => $.evolve({ ...next, edit: Option.none() }).emit(...(Equal.equals(initialValues, values) ? [] : [Events.Committed({ values })])) });
        const keyboardEdit = Option.filter(edit, ({ source }) => source === 'keyboard');
        return Message.match(message, {
            Pressed: ({ pointer, handleRadius }) => {
                const grips = gripsAt(tracks, pointer, handleRadius);
                const isOnTrack = trackPress === 'insert' && tracks.inline !== undefined && !nearestHandle(tracks.inline, pointer.inline, handleRadius.inline).isHit;
                const axis = grips.inline.indexes.length > 0 ? 'inline' : 'block';
                const index = grips[axis].indexes[0] ?? 0;
                const isHit = grips.inline.offset !== 0 || grips.block.offset !== 0;
                const next = isHit ? values : dragValues(tracks, { grips, values, initialValues: values }, pointer, trackPress === 'round-up');
                return isOnTrack ? $.set($.model).emit(Events.Inserted({ fraction: Number.clamp(pointer.inline, { minimum: 0, maximum: 1 }) })) : update({ source: 'pointer', initialValues: values, grips }, next).emit(Events.Focused({ index })).run(focusInput(axis, index));
            },
            Dragged: ({ pointer }) => Option.match(edit, { onNone: () => $.model, onSome: (current) => (current.source === 'pointer' ? update(current, dragValues(tracks, current, pointer, trackPress === 'round-up')) : $.model) }),
            Released: () => commit(edit),
            Cancelled: () => Option.match(edit, { onNone: () => $.model, onSome: ({ initialValues }) => $.evolve({ edit: Option.none() }).emit(...(Equal.equals(initialValues, values) ? [] : [Events.Reverted({ values: initialValues })])) }),
            Scrubbed: ({ value }) => step(tracks.inline === undefined ? 'block' : 'inline', 0, value),
            Stepped: ({ axis, index, value }) => step(axis, index, value),
            KeyReleased: () => commit(keyboardEdit),
            Focused: ({ axis, index }) => $.evolve({ focused: Option.some({ axis, index }) }).emit(Events.Focused({ index })),
            Blurred: () => commit(keyboardEdit, { focused: Option.none() }),
            ActiveIndexChanged: ({ index }) =>
                Option.match(
                    Option.filter(focused, (current) => current.index !== index),
                    { onNone: () => $.model, onSome: ({ axis }) => $.set($.model).run(focusInput(axis, index)) },
                ),
            DeletePressed: ({ index }) => $.set($.model).emit(Events.RemoveRequested({ index })),
        });
    },
    parts: (p, { edit }) => {
        const { tracks, disabled = false, tickSpacing } = p.props;
        const mainAxis = tracks.inline === undefined ? 'block' : 'inline';
        const isArea = tracks.inline !== undefined && tracks.block !== undefined;
        const values = Option.match(edit, { onNone: () => getValues(tracks), onSome: Struct.get('values') });
        const fractions = mapAxes((axis) => values[axis].map((value) => UndefinedOr.match(tracks[axis], { onUndefined: () => 0, onDefined: (track) => getFraction(track, value) })));
        const states = { 'data-dragging': Option.exists(edit, ({ source }) => source === 'pointer') ? '' : undefined, 'data-disabled': disabled ? '' : undefined };
        const directions = { inline: p.reads.direction?.direction === 'rtl' && !isArea ? -1 : 1, block: tracks.block?.reversed === true ? -1 : 1 };
        const handleKey =
            (axis: typeof Axis.Type, index: number) =>
            ({ key, shift, alt, ctrl, meta }: Html.KeyPayload) => {
                const rate = (shift ? pageSteps : 1) / (alt ? pageSteps : 1);
                const end = Option.flatMap(Option.fromUndefinedOr(tracks[axis]?.scale), ({ minimum, maximum }) => Option.fromUndefinedOr({ Home: minimum, End: maximum }[key]));
                const step = Option.map(Record.get(arrowSteps, key), ([keyAxis, steps]) => {
                    const target = isArea ? keyAxis : axis;
                    const position = Number.min(index, values[target].length - 1);
                    return Message.Stepped({ axis: target, index: position, value: tracks[target]?.scale.advance(values[target][position] ?? 0, steps * rate * directions[keyAxis]) ?? 0 });
                });
                const removal = p.props.trackPress === 'insert' && (key === 'Delete' || key === 'Backspace') ? Message.DeletePressed({ index }) : undefined;
                return ctrl || meta || disabled ? undefined : (removal ?? Option.getOrUndefined(Option.orElse(step, () => Option.map(end, (value) => Message.Stepped({ axis, index, value })))));
            };
        return {
            values,
            fractions,
            root: p.part('div', (b) =>
                b
                    .attrs({ ...states, 'data-axis': isArea ? undefined : mainAxis, dir: isArea ? 'ltr' : undefined })
                    .on('mousedown', () => undefined, { preventDefault: true })
                    .on('focusout', Message.Blurred())
                    .onMount(
                        tickSpacing === undefined
                            ? Pointer({ threshold: 0, disabled, axis: isArea ? undefined : { touch: mainAxis } })
                            : Scrub({ value: values[mainAxis][0] ?? 0, scale: tracks[mainAxis]?.scale ?? NumericScale.make({ step: 1 }), axis: mainAxis, pixelSensitivity: tickSpacing, inverted: true, wheel: 'both', disabled }).pipe(
                                  Mount.map(Scrub.Event.match({ Updated: ({ value }) => Message.Scrubbed({ value }), Committed: () => Message.Released(), Reverted: () => Message.Cancelled() })),
                              ),
                    ),
            ),
            handle: p.part(['div', 'span'], (b, inlineIndex: number | undefined, blockIndex?: number) =>
                b.attrs({ ...states, 'data-handle': '', 'aria-hidden': 'true' }).style({ '--handle-inline': UndefinedOr.map(inlineIndex, (index) => `${fractions.inline[index] ?? 0}`), '--handle-block': UndefinedOr.map(blockIndex, (index) => `${fractions.block[index] ?? 0}`) }),
            ),
            input: p.part('input', (b, axis: typeof Axis.Type, index: number) => {
                const { scale } = tracks[axis] ?? {};
                const isBounded = scale?.minimum !== undefined && scale.maximum !== undefined;
                const value = `${values[axis][index] ?? 0}`;
                return b
                    .ref(InputRef.at(`${axis}-${index}`))
                    .attrs(
                        isBounded
                            ? { type: 'range', min: `${scale.lowest}`, max: `${scale.highest}`, step: scale.step === undefined || scale.detents !== undefined ? 'any' : `${scale.step}`, 'aria-orientation': axis === 'block' ? 'vertical' : undefined }
                            : { type: 'text', role: 'spinbutton', inputmode: 'none', readonly: '', 'aria-valuenow': value },
                    )
                    .disabled(disabled)
                    .value(value)
                    .on('keydown', handleKey(axis, index), { preventDefault: true })
                    .on('keyup', Message.KeyReleased())
                    .on('focus', Message.Focused({ axis, index }))
                    .on('input', (event) => Message.Stepped({ axis, index, value: globalThis.Number(event.value) }))
                    .on('change', Message.KeyReleased());
            }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Handles };
