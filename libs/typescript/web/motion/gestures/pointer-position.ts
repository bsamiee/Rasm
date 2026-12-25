import { Effect, MutableRef, Record, Schema, Stream, Struct } from 'effect';
import { Mount } from 'effect/ui';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ within: Schema.optionalKey(Schema.String), range: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))), transition: Schema.optionalKey(Transition) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<never> => {
    const held = MutableRef.make(Record.map({ x: 0, y: 0, near: 0, present: 0 }, MotionValue.rest));
    const frame = Effect.callback<number>((resume) => {
        const request = requestAnimationFrame((now) => resume(Effect.succeed(now)));
        return Effect.sync(() => cancelAnimationFrame(request));
    });
    return Stream.switchMap(changes, ({ within, range, transition = Transition.spring('200 millis') }) => {
        const area = within === undefined ? node : (node.closest<HTMLElement>(within) ?? node);
        const locate = ({ clientX, clientY }: PointerEvent) => {
            const { left, top, width, height } = node.getBoundingClientRect();
            const x = clientX - left - width / 2;
            const y = clientY - top - height / 2;
            return { x: (2 * x) / width, y: (2 * y) / height, near: Math.max(0, 1 - Math.hypot(x, y) / (range ?? Math.hypot(width, height) / 2)), present: 1 };
        };
        const leave = () =>
            held.pipe(
                MutableRef.get,
                Record.map(({ to }) => to),
                Struct.assign({ near: 0, present: 0 }),
            );
        const draw = (now: number) => {
            const read = held.pipe(
                MutableRef.get,
                Record.map((value) => value.at(now, transition)),
            );
            Object.entries(read).forEach(([name, { value }]) => node.style.setProperty(`--pointer-${name}`, `${value}`));
            return Object.values(read).every(({ settled }) => settled);
        };
        const settle = frame.pipe(Effect.map(draw), Effect.repeat({ until: (settled) => settled }), Stream.fromEffectDrain);
        const retarget = ({ now, target }: { readonly now: number; readonly target: Readonly<Record<'x' | 'y' | 'near' | 'present', number>> }) => {
            const arrives = MutableRef.get(held).present.at(now, transition).value === 0;
            const place = Record.map({ x: target.x, y: target.y }, MotionValue.rest);
            return held.pipe(MutableRef.update((values) => Record.map(arrives ? { ...values, ...place } : values, (value, name) => value.toward(target[name], now, transition))));
        };
        const heard = Stream.merge(
            Stream.fromEventListener<PointerEvent>(area, 'pointermove').pipe(
                Stream.filter(({ pointerType }) => pointerType !== 'touch' && MotionToken.hasTravel(node)),
                Stream.map((event) => ({ now: event.timeStamp, target: locate(event) })),
            ),
            Stream.fromEventListener<PointerEvent>(area, 'pointerleave').pipe(Stream.map(({ timeStamp }) => ({ now: timeStamp, target: leave() }))),
        );
        return Stream.concat(Stream.succeed(held), Stream.map(heard, retarget)).pipe(Stream.switchMap(() => settle));
    });
};

const PointerPosition = Object.assign(Mount.makeStream('PointerPosition', { args: Options }, stream), { Options, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PointerPosition };
