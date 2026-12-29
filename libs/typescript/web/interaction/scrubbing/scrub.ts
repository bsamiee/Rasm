import { Array, Data, Duration, Option, Record, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { arrowDirection } from '#/keyboard/arrow-direction';
import { Move } from '#/pointer/move';
import { Wheel } from '#/scroll/wheel';
import { NumericScale } from '#/scrubbing/numeric-scale';
import { SynchronousStream } from '#/synchronous-stream';
import { track } from '#/track';
import { withLatest } from '#/with-latest';

// --- [VALUES] --------------------------------------------------------------------------

const keys: Record.ReadonlyRecord<string, { readonly axis: typeof Wheel.Axis.Type; readonly sign: number; readonly to?: 'page' | 'end' }> = {
    ...Record.map(arrowDirection, ({ x, y }): { readonly axis: typeof Wheel.Axis.Type; readonly sign: number } => ({ axis: x === 0 ? 'block' : 'inline', sign: x - y })),
    PageUp: { axis: 'block', sign: 1, to: 'page' },
    PageDown: { axis: 'block', sign: -1, to: 'page' },
    End: { axis: 'inline', sign: 1, to: 'end' },
    Home: { axis: 'inline', sign: -1, to: 'end' },
};

// --- [TYPES] ---------------------------------------------------------------------------

const Channel = { value: Schema.Finite, scale: NumericScale };

const Feel = Schema.Struct({
    pixelSensitivity: Schema.optional(Schema.Finite),
    threshold: Schema.optional(Schema.Finite),
    fine: Schema.optional(Schema.Finite),
    coarse: Schema.optional(Schema.Finite),
    inverted: Schema.optional(Schema.Boolean),
    wheel: Schema.optional(Schema.Literals([...Wheel.Axis.literals, 'both'])),
    settle: Schema.optional(Schema.Duration),
    disabled: Schema.optional(Schema.Boolean),
});

const Args = Schema.Struct({ ...Channel, axis: Schema.optional(Wheel.Axis), ...Feel.fields });

const PlaneArgs = Schema.Struct({ ...Struct.Record(Wheel.Axis.literals, Schema.Struct(Channel)), ...Feel.fields });

const Values = Schema.Struct(Struct.Record(Wheel.Axis.literals, Schema.Finite));

const Event = UiSchema.TaggedEnum({ Updated: { value: Schema.Finite }, Committed: { value: Schema.Finite, from: Schema.Finite }, Reverted: { value: Schema.Finite } });

const PlaneEvent = UiSchema.TaggedEnum({ Updated: Values.fields, Committed: { ...Values.fields, from: Values }, Reverted: Values.fields });

type Channels<Key extends string> = Record.ReadonlyRecord<Key, { readonly value: number; readonly scale: NumericScale; readonly axis: typeof Wheel.Axis.Type }>;

interface Report<Key extends string, Out> {
    readonly Updated: (values: Record.ReadonlyRecord<Key, number>) => Out;
    readonly Committed: (values: Record.ReadonlyRecord<Key, number>, from: Record.ReadonlyRecord<Key, number>) => Out;
    readonly Reverted: (values: Record.ReadonlyRecord<Key, number>) => Out;
}

class Edit extends Data.Class<{ readonly origin: number; readonly sentValues: readonly number[]; readonly base: number; readonly anchor: number; readonly offset: number; readonly rate: number; readonly isOverridden: boolean }> {
    static readonly begin = (value: number, rate = 1): Edit => new Edit({ origin: value, sentValues: [value], base: value, anchor: 0, offset: 0, rate, isOverridden: false });

    currentValue(value: number): number {
        return this.sentValues.includes(value) ? (this.sentValues.at(-1) ?? value) : value;
    }

    from(value: number): number {
        return this.isOverridden || !this.sentValues.includes(value) ? value : this.origin;
    }

    write(value: number, next: number): Edit {
        return new Edit({ ...this, sentValues: [value, ...this.sentValues.slice(this.sentValues.indexOf(value) + 1), next] });
    }

    drag(offset: number, rate: number, { value, scale }: { readonly value: number; readonly scale: NumericScale }): Edit {
        const { base, anchor } = rate === this.rate ? this : { base: this.currentValue(value), anchor: this.offset };
        const steps = (offset - anchor) * rate;
        const next = rate < 1 ? scale.advance(base, steps) : scale.drag(base, steps);
        return this.isOverridden || !this.sentValues.includes(value) ? new Edit({ ...this, isOverridden: true }) : new Edit({ ...this.write(value, next), base, anchor, offset, rate });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const rateOf = ({ fine = 0.1, coarse = 10 }: typeof Feel.Type, { shift, alt }: { readonly shift: boolean; readonly alt: boolean }) => (shift === alt ? 1 : Number(shift) * coarse + Number(alt) * fine);

const settleOf = ({ settle = Duration.millis(100) }: typeof Feel.Type) => settle;

const limitOf = ({ highest, lowest }: NumericScale, sign: number) => (sign > 0 ? highest : lowest);

const isSame = Record.makeEquivalence<string, number>(Object.is);

const scrub = <Now extends typeof Feel.Type, Key extends string, Out>(node: HTMLElement, args: Now, changes: Stream.Stream<Now>, channelsOf: (now: Now) => Channels<Key>, report: Report<Key, Out>): Stream.Stream<Out> => {
    interface Session {
        readonly edits: Record.ReadonlyRecord<Key, Edit>;
        readonly time: number;
        readonly turning: boolean;
    }
    type Step = (session: Session, now: Now) => readonly [Session, readonly Out[]];
    const step = (session: Session, emit: readonly Out[] = []): readonly [Session, readonly Out[]] => [session, emit];
    const findChannel = (now: Now, axis: typeof Wheel.Axis.Type) => {
        const channels = Record.values(channelsOf(now));
        return Array.findFirst(channels, (channel) => channels.length === 1 || channel.axis === axis);
    };
    const begin = (now: Now, time: number, rate?: number): Session => ({ edits: Record.map(channelsOf(now), ({ value }) => Edit.begin(value, rate)), time, turning: false });
    const valuesOf = ({ edits }: Session, now: Now) => Record.map(channelsOf(now), ({ value }, key) => edits[key].currentValue(value));
    const updateEdits = (session: Session, now: Now, edit: (edit: Edit, channel: Channels<Key>[Key]) => Edit): Session => ({ ...session, edits: Record.map(channelsOf(now), (channel, key) => edit(session.edits[key], channel)) });
    const reportUpdate = (session: Session, next: Session, now: Now) => {
        const values = valuesOf(next, now);
        return isSame(values, valuesOf(session, now)) ? [] : [report.Updated(values)];
    };
    const reportEnd = (session: Session, now: Now, write: Report<Key, Out>['Committed']) => {
        const values = valuesOf(session, now);
        const from = Record.map(channelsOf(now), ({ value }, key) => session.edits[key].from(value));
        return isSame(values, from) ? [] : [write(values, from)];
    };
    const writeValue = (session: Session, now: Now, axis: typeof Wheel.Axis.Type, next: (value: number, scale: NumericScale) => number) => {
        const aim = findChannel(now, axis);
        return updateEdits(session, now, (edit, channel) => (Option.exists(aim, (other) => other.axis === channel.axis) ? edit.write(channel.value, next(edit.currentValue(channel.value), channel.scale)) : edit));
    };

    const handleKey = (event: KeyboardEvent, latest: Now) => {
        const { key, shiftKey, altKey, timeStamp } = event;
        const mirrored = node.matches(':dir(rtl)') ? -1 : 1;
        const isOurs = latest.disabled !== true && event.composedPath()[0] === node && !(event.ctrlKey || event.metaKey);
        return Record.get(keys, key).pipe(
            Option.filter(({ axis, sign, to }) => isOurs && (to !== 'end' || Option.exists(findChannel(latest, axis), ({ scale }) => Number.isFinite(limitOf(scale, sign))))),
            Option.map(({ axis, sign, to }) => {
                const press: Step = (last, now) => {
                    const session = timeStamp - last.time > Duration.toMillis(settleOf(now)) ? begin(now, timeStamp) : { ...last, time: timeStamp };
                    const steps = sign * (to === 'page' ? (now.coarse ?? 10) : 1) * (axis === 'inline' ? mirrored : 1) * rateOf(now, { shift: shiftKey, alt: altKey });
                    const next = writeValue(session, now, axis, (value, scale) => (to === 'end' ? limitOf(scale, sign) : scale.advance(value, steps)));
                    const values = valuesOf(next, now);
                    const from = valuesOf(session, now);
                    return step(next, isSame(values, from) ? [] : [report.Updated(values), report.Committed(values, from)]);
                };
                return { state: undefined, emit: [press], consume: true };
            }),
            Option.getOrUndefined,
        );
    };

    const moveOf = (now: Now): typeof Move.Args.Type => {
        const [only, ...others] = Record.values(channelsOf(now));
        return { axis: others.length === 0 ? only?.axis : undefined, threshold: now.threshold, disabled: now.disabled };
    };
    const drags = Move.stream(node, moveOf(args), Stream.map(changes, moveOf)).pipe(
        Stream.map(
            (event): Step =>
                (session, now) =>
                    Move.Event.matchOrElse(
                        event,
                        {
                            Started: ({ time, ...by }) => step(begin(now, time, rateOf(now, by))),
                            Moved: ({ offset, time, ...by }) => {
                                const travel = { inline: offset.inline, block: -offset.block };
                                const next = updateEdits({ ...session, time }, now, (edit, channel) => edit.drag(((now.inverted === true ? -1 : 1) * travel[channel.axis]) / (now.pixelSensitivity ?? 4), rateOf(now, by), channel));
                                return step(next, reportUpdate(session, next, now));
                            },
                            Ended: () => step(session, reportEnd(session, now, report.Committed)),
                            Cancelled: () =>
                                step(
                                    session,
                                    reportEnd(session, now, (_, from) => report.Reverted(from)),
                                ),
                        },
                        () => step(session),
                    ),
        ),
    );

    const wheelOf = (now: Now): typeof Wheel.Args.Type => {
        const axes = Wheel.Axis.literals.filter((axis) => now.disabled !== true && (now.wheel === 'both' || now.wheel === axis));
        const towards = axes.flatMap((axis) =>
            Option.match(findChannel(now, axis), {
                onNone: () => [],
                onSome: ({ value, scale }) => [...(scale.canMove(value, 1) ? [axis === 'inline' ? ('inline-end' as const) : ('block-start' as const)] : []), ...(scale.canMove(value, -1) ? [axis === 'inline' ? ('inline-start' as const) : ('block-end' as const)] : [])],
            }),
        );
        return { towards, gap: settleOf(now), focused: true };
    };
    const turns = Wheel.stream(node, wheelOf(args), Stream.map(changes, wheelOf)).pipe(
        Stream.map(
            (event): Step =>
                (last, now) =>
                    Wheel.Event.match(event, {
                        Moved: ({ axis, steps, by, alt, time }) => {
                            const session = last.turning ? { ...last, time } : { ...begin(now, time), turning: true };
                            const count = (axis === 'block' ? -1 : 1) * (alt ? steps * rateOf(now, { shift: false, alt }) : by);
                            const next = writeValue(session, now, axis, (value, scale) => scale.advance(value, count));
                            return step(next, reportUpdate(session, next, now));
                        },
                        Ended: () => step({ ...last, turning: false }, last.turning ? reportEnd(last, now, report.Committed) : []),
                    }),
        ),
    );

    const presses = track<Now, undefined, Step>({ initial: undefined, listeners: [[node, { keydown: (_, event, now) => handleKey(event, now) }, { capture: true }]] }, args, changes);
    return withLatest(args, changes, SynchronousStream.merge<Step>([drags, turns, presses])).pipe(
        Stream.mapAccum(
            () => begin(args, -Infinity),
            (session, [apply, now]) => apply(session, now),
        ),
    );
};

const line = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    scrub<typeof Args.Type, 'value', typeof Event.Type>(node, args, changes, ({ value, scale, axis = 'inline' }) => ({ value: { value, scale, axis } }), { Updated: Event.Updated, Committed: ({ value }, { value: from }) => Event.Committed({ value, from }), Reverted: Event.Reverted });

const plane = (node: HTMLElement, args: typeof PlaneArgs.Type, changes: Stream.Stream<typeof PlaneArgs.Type> = Stream.succeed(args)): Stream.Stream<typeof PlaneEvent.Type> =>
    scrub<typeof PlaneArgs.Type, typeof Wheel.Axis.Type, typeof PlaneEvent.Type>(node, args, changes, ({ inline, block }) => ({ inline: { ...inline, axis: 'inline' }, block: { ...block, axis: 'block' } }), {
        Updated: PlaneEvent.Updated,
        Committed: (values, from) => PlaneEvent.Committed({ ...values, from }),
        Reverted: PlaneEvent.Reverted,
    });

const Scrub = Object.assign(Mount.makeStream('Scrub', { args: Args }, line), { Args, Event, rate: rateOf, stream: line, Plane: Object.assign(Mount.makeStream('Scrub.Plane', { args: PlaneArgs }, plane), { Args: PlaneArgs, Event: PlaneEvent, stream: plane }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scrub };
