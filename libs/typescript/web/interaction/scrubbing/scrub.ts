import { Array, Duration, Option, Record, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Move } from '#/pointer/move';
import { NumericScale } from '#/scrubbing/scale';
import { track } from '#/track';
import { withLatest } from '#/with-latest';

// --- [VALUES] --------------------------------------------------------------------------

const settle = Duration.millis(100);

const strides: Record.ReadonlyRecord<string, readonly [sign: 1 | -1, by: 'step' | 'text' | 'page']> = { ArrowRight: [1, 'text'], ArrowLeft: [-1, 'text'], ArrowUp: [1, 'step'], ArrowDown: [-1, 'step'], PageUp: [1, 'page'], PageDown: [-1, 'page'] };

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    value: Schema.Finite,
    scale: NumericScale,
    axis: Schema.optional(Schema.Literals(['inline', 'block'])),
    travel: Schema.optional(Schema.Finite),
    fine: Schema.optional(Schema.Finite),
    coarse: Schema.optional(Schema.Finite),
    wheel: Schema.optional(Schema.Boolean),
    disabled: Schema.optional(Schema.Boolean),
});

const Event = UiSchema.TaggedEnum({ Changed: { value: Schema.Finite }, Committed: { value: Schema.Finite, from: Schema.Finite }, Reverted: { value: Schema.Finite } });

interface Edit {
    readonly from: number;
    readonly sent: readonly [number, ...number[]];
    readonly base: number;
    readonly anchor: number;
    readonly along: number;
    readonly rate: number;
    readonly lost: boolean;
}

interface Turn {
    readonly sent: readonly number[];
    readonly rest: number;
    readonly from?: number | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const rateOf = ({ fine = 0.1, coarse = 10 }: typeof Args.Type, { shift, alt }: { readonly shift: boolean; readonly alt: boolean }) => (shift === alt ? 1 : Number(shift) * coarse + Number(alt) * fine);

const latest = (sent: readonly number[], value: number) => (sent.includes(value) ? (sent.at(-1) ?? value) : value);

const pending = (sent: readonly number[], value: number, next: number): readonly [number, ...number[]] => [value, ...sent.slice(sent.indexOf(value) + 1), next];

const begin = (value: number, rate: number): Edit => ({ from: value, sent: [value], base: value, anchor: 0, along: 0, rate, lost: false });

const drag = (edit: Edit, along: number, rate: number, { value, scale }: typeof Args.Type) => {
    const shown = latest(edit.sent, value);
    const { base, anchor } = rate === edit.rate ? edit : { base: shown, anchor: edit.along };
    const steps = (along - anchor) * rate;
    const next = rate < 1 ? scale.advance(base, steps) : scale.drag(base, steps);
    const lost = edit.lost || !edit.sent.includes(value);
    return lost ? { edit: { ...edit, lost }, emit: [] } : { edit: { ...edit, base, anchor, along, rate, sent: pending(edit.sent, value, next) }, emit: next === shown ? [] : [Event.Changed({ value: next })] };
};

const press = (node: Element, turn: Turn, { key, shiftKey, altKey }: KeyboardEvent, args: typeof Args.Type) => {
    const { scale, value } = args;
    const units = { step: 1, text: node.matches(':dir(rtl)') ? -1 : 1, page: rateOf(args, { shift: true, alt: false }) };
    const from = latest(turn.sent, value);
    return Record.get(strides, key).pipe(
        Option.map(([sign, by]) => scale.advance(from, sign * units[by] * rateOf(args, { shift: shiftKey, alt: altKey }))),
        Option.orElse(() => Option.flatMap(Record.get<string, number | undefined>({ Home: scale.minimum, End: scale.maximum }, key), Option.fromUndefinedOr)),
        Option.map((next) => ({ state: { ...turn, sent: pending(turn.sent, value, next) }, emit: next === from ? [] : [Event.Changed({ value: next }), Event.Committed({ value: next, from })], consume: true, after: settle })),
        Option.getOrUndefined,
    );
};

const notches = (event: WheelEvent, delta: number) => {
    const reported = Math.abs(Number(Reflect.get(event, delta === event.deltaX ? 'wheelDeltaX' : 'wheelDeltaY') ?? 0)) / 120;
    return event.deltaMode === WheelEvent.DOM_DELTA_PIXEL && !(Number.isInteger(reported) && reported > 0) ? 0 : Math.max(1, reported);
};

const roll = (node: Element, turn: Turn, event: WheelEvent, args: typeof Args.Type) => {
    const { scale, value, travel = 4 } = args;
    const sideways = Math.abs(event.deltaX) > Math.abs(event.deltaY);
    const delta = sideways ? event.deltaX : event.deltaY;
    const notched = notches(event, delta);
    const direction = sideways && !node.matches(':dir(rtl)') ? 1 : -1;
    const steps = Math.sign(delta) * direction * (notched === 0 ? Math.abs(delta) / (travel * 4) : notched) * (event.altKey ? rateOf(args, { shift: false, alt: true }) : 1);
    const from = latest(turn.sent, value);
    const total = turn.rest + steps;
    const whole = event.altKey ? total : Math.trunc(total);
    const next = scale.advance(from, whole);
    const moves = turn.from !== undefined || scale.canMove(from, steps);
    return moves && steps !== 0 ? { state: { sent: pending(turn.sent, value, next), rest: total - whole, from: turn.from ?? from }, emit: next === from ? [] : [Event.Changed({ value: next })], consume: true, after: settle } : undefined;
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> => {
    const options = ({ axis = 'inline', disabled }: typeof Args.Type) => ({ axis, threshold: 3, disabled });
    const drags = withLatest(args, changes, Move.stream(node, options(args), Stream.map(changes, options))).pipe(
        Stream.mapAccum(
            () => begin(args.value, 1),
            (edit, [event, now]) =>
                Move.Event.matchOrElse(
                    event,
                    {
                        Started: (held) => [begin(now.value, rateOf(now, held)), Array.empty<typeof Event.Type>()] as const,
                        Moved: ({ offset, ...held }) => {
                            const next = drag(edit, (now.axis === 'block' ? -offset.block : offset.inline) / (now.travel ?? 4), rateOf(now, held), now);
                            return [next.edit, next.emit] as const;
                        },
                        Ended: () => {
                            const value = latest(edit.sent, now.value);
                            return [edit, edit.lost || value === edit.from ? [] : [Event.Committed({ value, from: edit.from })]] as const;
                        },
                        Cancelled: () => [edit, edit.lost ? [] : [Event.Reverted({ value: edit.from })]] as const,
                    },
                    () => [edit, []] as const,
                ),
        ),
    );
    const turns = track<typeof Args.Type, Turn, typeof Event.Type>(
        {
            initial: { sent: [], rest: 0 },
            listeners: [
                [
                    node,
                    {
                        keydown: (turn, event, now) => (now.disabled !== true && event.target === node && !(event.ctrlKey || event.metaKey) ? press(node, turn, event, now) : undefined),
                        wheel: (turn, event, now) => (now.wheel === true && now.disabled !== true && !event.ctrlKey && node.matches(':focus-within') ? roll(node, turn, event, now) : undefined),
                    },
                    { capture: true, passive: false },
                ],
            ],
            onElapsed: ({ sent, from }, { value }) => {
                const reached = latest(sent, value);
                return { state: { sent: [], rest: 0 }, emit: from === undefined || from === reached ? [] : [Event.Committed({ value: reached, from })] };
            },
        },
        args,
        changes,
    );
    return Stream.merge(drags, turns);
};

const Scrub = Object.assign(Mount.makeStream('Scrub', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scrub };
