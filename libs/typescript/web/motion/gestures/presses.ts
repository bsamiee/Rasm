import { Array, Duration, Effect, FiberSet, MutableRef, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const HELD = -1;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ lifetime: Schema.optionalKey(Schema.Duration), most: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))) });

interface Press {
    readonly pointerId: number;
    readonly place: readonly [x: number, y: number];
    readonly began: number;
    readonly ended: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const signal = yield* Effect.abortSignal;
            const schedule = yield* FiberSet.makeRuntime();
            const latest = MutableRef.make(args);
            const alive = MutableRef.make<readonly Press[]>([]);
            const change = (step: (presses: readonly Press[]) => readonly Press[]) => {
                const numbers = MutableRef.updateAndGet(alive, step).flatMap(({ place, began, ended }) => [...place, began, ended]);
                node.style.setProperty('--presses', numbers.join(' ') || '0');
            };
            const begin = ({ pointerId, timeStamp }: PointerEvent, x: number, y: number) => {
                const { left, top, width, height } = node.getBoundingClientRect();
                const place = [(2 * (x - left)) / width - 1, (2 * (y - top)) / height - 1] as const;
                change((presses) => Array.takeRight([...presses, { pointerId, place, began: timeStamp / 1000, ended: HELD }], MutableRef.get(latest).most ?? 8));
            };
            const end = ({ pointerId, timeStamp }: PointerEvent) => {
                const { lifetime = Duration.seconds(4) } = MutableRef.get(latest);
                const ended = timeStamp / 1000;
                change(Array.map((press) => (press.pointerId === pointerId && press.ended === HELD ? { ...press, ended } : press)));
                schedule(Effect.sync(() => change(Array.filter((press) => press.ended === HELD || press.ended > ended))).pipe(Effect.delay(lifetime)));
            };
            node.addEventListener(
                'pointerdown',
                (event) => {
                    if (event.button === 0 && MotionToken.hasTravel(node)) {
                        begin(event, event.clientX, event.clientY);
                    }
                },
                { signal },
            );
            node.addEventListener(
                'click',
                (event) => {
                    if (event.detail === 0 && event.target instanceof Element && event.target.matches(':focus-visible') && MotionToken.hasTravel(node)) {
                        const { left, top, width, height } = event.target.getBoundingClientRect();
                        begin(event, left + width / 2, top + height / 2);
                        end(event);
                    }
                },
                { signal },
            );
            node.ownerDocument.addEventListener('pointerup', end, { signal });
            node.ownerDocument.addEventListener('pointercancel', end, { signal });
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => MutableRef.set(latest, next))),
                Effect.forkScoped,
            );
        }),
    );

const Presses = Object.assign(Mount.makeStream('Presses', { args: Options }, stream), { Options, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presses };
