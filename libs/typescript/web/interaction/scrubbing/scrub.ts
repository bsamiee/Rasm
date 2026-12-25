import { Array, Option, Record, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Move } from '#/pointer/move';
import { NumericScale } from '#/scrubbing/scale';
import { track } from '#/track';
import { withLatest } from '#/with-latest';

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

const Event = UiSchema.TaggedEnum({ Changed: { value: Schema.Finite }, Committed: { value: Schema.Finite }, Reverted: { value: Schema.Finite } });

interface Turn {
    readonly rest: number;
    readonly sent: readonly number[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const wheelUnits = [1, 16, 400];

const arrows: Record.ReadonlyRecord<string, readonly [steps: number, along?: 'text']> = { ArrowRight: [1, 'text'], ArrowLeft: [-1, 'text'], ArrowUp: [1], ArrowDown: [-1], PageUp: [10], PageDown: [-10] };

const precision = ({ fine = 0.1, coarse = 10 }: typeof Args.Type, { shift, alt }: { readonly shift: boolean; readonly alt: boolean }) => (shift ? coarse : 1) * (alt ? fine : 1);

const latest = ({ sent }: Turn, { value }: typeof Args.Type) => (sent.includes(value) ? (sent.at(-1) ?? value) : value);

const settled = ({ sent }: Turn, args: typeof Args.Type, value: number, rest = 0) => ({ state: { rest, sent: [...(sent.includes(args.value) ? sent : [args.value]), value] }, emit: [Event.Changed({ value }), Event.Committed({ value })], take: true, after: '100 millis' as const });

const target = (node: Element, args: typeof Args.Type, value: number, { key, shiftKey, altKey }: KeyboardEvent): Option.Option<number> => {
    const { scale } = args;
    const sign = node.matches(':dir(rtl)') ? -1 : 1;
    return Record.get(arrows, key).pipe(
        Option.map(([steps, along]) => scale.advance(value, steps * (along === undefined ? 1 : sign) * precision(args, { shift: shiftKey, alt: altKey }))),
        Option.orElse(() => Option.flatMap(Record.get<string, number | undefined>({ Home: scale.minimum, End: scale.maximum }, key), Option.fromUndefinedOr)),
    );
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> => {
    const drag = ({ axis = 'inline', disabled }: typeof Args.Type) => ({ axis, threshold: 3, disabled });
    const drags = withLatest(args, changes, Move.stream(node, drag(args), Stream.map(changes, drag))).pipe(
        Stream.mapAccum(
            () => ({ from: args.value, to: args.value }),
            ({ from, to }, [event, now]) =>
                Move.Event.matchOrElse(
                    event,
                    {
                        Started: () => [{ from: now.value, to: now.value }, Array.empty<typeof Event.Type>()] as const,
                        Moved: ({ offset, ...held }) => {
                            const { axis, scale, travel = 4 } = now;
                            const value = scale.advance(from, ((axis === 'block' ? -offset.block : offset.inline) / travel) * precision(now, held));
                            return [{ from, to: value }, value === to ? [] : [Event.Changed({ value })]] as const;
                        },
                        Ended: () => [{ from, to }, to === from ? [] : [Event.Committed({ value: to })]] as const,
                        Cancelled: () => [{ from, to: from }, [Event.Reverted({ value: from })]] as const,
                    },
                    () => [{ from, to }, []] as const,
                ),
        ),
    );
    const turns = track<typeof Args.Type, Turn, typeof Event.Type>(
        {
            initial: { rest: 0, sent: [] },
            listeners: [
                [
                    node,
                    {
                        keydown: (turn, event, now) =>
                            now.disabled !== true && event.target === node && !(event.ctrlKey || event.metaKey)
                                ? target(node, now, latest(turn, now), event).pipe(
                                      Option.map((value) => settled(turn, now, value)),
                                      Option.getOrUndefined,
                                  )
                                : undefined,
                        wheel: (turn, { ctrlKey, deltaX, deltaY, deltaMode, shiftKey, altKey }, now) => {
                            const { scale, wheel, disabled, travel = 4 } = now;
                            const delta = Math.abs(deltaX) > Math.abs(deltaY) ? deltaX : -deltaY;
                            const steps = turn.rest + (delta * (wheelUnits[deltaMode] ?? 1) * precision(now, { shift: false, alt: altKey })) / (travel * (shiftKey ? 1 : 4));
                            const whole = Math.trunc(steps);
                            const turned = whole === 0 ? { state: { ...turn, rest: steps }, take: true } : settled(turn, now, scale.advance(latest(turn, now), whole), steps - whole);
                            return wheel === true && disabled !== true && !ctrlKey && node.matches(':focus-within') ? turned : undefined;
                        },
                    },
                    { passive: false },
                ],
            ],
            elapsed: ({ rest }) => ({ state: { rest, sent: [] } }),
        },
        args,
        changes,
    );
    return Stream.merge(drags, turns);
};

const Scrub = Object.assign(Mount.makeStream('Scrub', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scrub };
