import { Effect, MutableRef, Option, Record, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ within: Schema.optionalKey(Schema.String), range: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))), transition: Schema.optionalKey(Transition) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const latest = MutableRef.make(args);
            const held = MutableRef.make(Record.map({ x: 0, y: 0, near: 0, present: 0 }, MotionValue.rest));
            const request = MutableRef.make(Option.none<number>());
            const watched = MutableRef.make(Option.none<AbortController>());
            const at = (now: number) => {
                const { transition = Transition.spring('200 millis') } = MutableRef.get(latest);
                return held.pipe(
                    MutableRef.get,
                    Record.map((value) => value.at(now, transition)),
                );
            };
            const draw = (now: number) => {
                const read = at(now);
                Object.entries(read).forEach(([name, { value }]) => node.style.setProperty(`--pointer-${name}`, `${value}`));
                MutableRef.set(request, Object.values(read).every(({ settled }) => settled) ? Option.none() : Option.some(requestAnimationFrame(draw)));
            };
            const aim = (now: number, target: Readonly<Record<'x' | 'y' | 'near' | 'present', number>>) => {
                const { transition = Transition.spring('200 millis') } = MutableRef.get(latest);
                const place = at(now).present.value === 0 ? Record.map({ x: target.x, y: target.y }, MotionValue.rest) : {};
                held.pipe(MutableRef.update((values) => Record.map({ ...values, ...place }, (value, name) => value.toward(target[name], now, transition))));
                request.pipe(MutableRef.update(Option.orElseSome(() => requestAnimationFrame(draw))));
            };
            const locate = ({ clientX, clientY }: PointerEvent) => {
                const { left, top, width, height } = node.getBoundingClientRect();
                const { range = Math.hypot(width, height) / 2 } = MutableRef.get(latest);
                const x = clientX - left - width / 2;
                const y = clientY - top - height / 2;
                return { x: (2 * x) / width, y: (2 * y) / height, near: Math.max(0, 1 - Math.hypot(x, y) / range), present: 1 };
            };
            const watch = () => {
                const { within } = MutableRef.get(latest);
                const area = within === undefined ? node : (node.closest<HTMLElement>(within) ?? node);
                const stop = new AbortController();
                area.addEventListener(
                    'pointermove',
                    (event) => {
                        if (event.pointerType !== 'touch' && MotionToken.hasTravel(node)) {
                            aim(event.timeStamp, locate(event));
                        }
                    },
                    { signal: stop.signal },
                );
                area.addEventListener('pointerleave', ({ timeStamp }) => aim(timeStamp, { ...Record.map(MutableRef.get(held), ({ to }) => to), near: 0, present: 0 }), { signal: stop.signal });
                watched.pipe(
                    MutableRef.getAndSet(Option.some(stop)),
                    Option.map((previous) => previous.abort()),
                );
            };
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    watched.pipe(
                        MutableRef.get,
                        Option.map((stop) => stop.abort()),
                    );
                    request.pipe(MutableRef.get, Option.map(cancelAnimationFrame));
                }),
            );
            watch();
            draw(0);
            yield* changes.pipe(
                Stream.runForEach((next) =>
                    Effect.sync(() => {
                        MutableRef.set(latest, next);
                        watch();
                    }),
                ),
                Effect.forkScoped,
            );
        }),
    );

const PointerPosition = Object.assign(Mount.makeStream('PointerPosition', { args: Options }, stream), { Options, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PointerPosition };
