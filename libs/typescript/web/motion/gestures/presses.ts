import { Point } from '@rasm/web-interaction/point';
import { Array, Duration, Effect, FiberSet, flow, identity, MutableHashMap, MutableRef, Number, Option, Random, Record, Schedule, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';
import { millisecondsToSeconds } from 'motion-utils';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const REST = { '--press-progress': '1', '--press-x': '0', '--press-y': '0', '--presses': '0' };

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Args = Schema.Struct({
    area: Schema.optionalKey(Schema.String),
    ignore: Schema.optionalKey(Schema.String),
    limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    lifetime: Schema.optionalKey(Schema.Duration),
    progress: Schema.optionalKey(Schema.Duration),
    trail: Schema.optionalKey(Schema.Struct({ spacing: Positive, strength: Schema.optionalKey(Positive) })),
    repeat: Schema.optionalKey(Schema.Struct({ interval: Schema.Duration, position: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])), strength: Schema.optionalKey(Positive) })),
});

interface Press {
    readonly position: readonly [x: number, y: number];
    readonly startTime: number;
    readonly endTime: number;
    readonly strength: number;
    readonly pointerId: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const signal = yield* Effect.abortSignal;
            const schedule = yield* FiberSet.makeRuntime();
            const page = node.ownerDocument;
            const latest = MutableRef.make(args);
            const currentPresses = MutableRef.make<readonly Press[]>([]);
            const trails = MutableHashMap.empty<number, Press['position']>();
            const change = (step: (presses: readonly Press[]) => readonly Press[], until = Infinity) => {
                const { limit = 8, lifetime = Duration.seconds(4) } = MutableRef.get(latest);
                const presses = MutableRef.updateAndGet(
                    currentPresses,
                    flow(
                        step,
                        Array.sortWith(({ endTime }) => endTime, Number.Order),
                        Array.takeRight(limit),
                    ),
                );
                const numbers = presses.flatMap(({ position, startTime, endTime, strength }) => [...position, millisecondsToSeconds(startTime), endTime === Infinity ? -1 : millisecondsToSeconds(endTime), strength]);
                node.style.setProperty('--presses', numbers.join(' ') || REST['--presses']);
                Object.assign(node.dataset, { pressHeld: presses.some(({ endTime }) => endTime === Infinity) });
                schedule(
                    until < Infinity
                        ? Effect.delay(
                              Effect.sync(() => change(Array.filter(({ endTime }) => endTime > until))),
                              lifetime,
                          )
                        : Effect.void,
                );
            };
            const record = (positions: Array.NonEmptyReadonlyArray<Press['position']>, startTime: number, { endTime = startTime, strength = 1, pointerId = -1 }: Partial<Press> = {}) => {
                if (node.checkVisibility() && MotionToken.hasTravel(node)) {
                    const { progress } = MutableRef.get(latest);
                    const [x, y] = Array.lastNonEmpty(positions);
                    change(Array.appendAll(positions.map((position) => ({ position, startTime, endTime, strength, pointerId }))), endTime);
                    node.style.setProperty('--press-x', `${x}`);
                    node.style.setProperty('--press-y', `${y}`);
                    if (progress !== undefined) {
                        node.animate({ '--press-progress': ['0', '1'] }, Duration.toMillis(progress));
                    }
                }
            };
            const release = (event: Event) => {
                const isReleased = ({ endTime, pointerId }: Press) => endTime === Infinity && (!(event instanceof PointerEvent) || event.pointerId === pointerId);
                if (MutableRef.get(currentPresses).some(isReleased)) {
                    change(
                        Array.map((press) => (isReleased(press) ? { ...press, endTime: event.timeStamp } : press)),
                        event.timeStamp,
                    );
                }
            };
            const toLocalPoints = (points: Array.NonEmptyReadonlyArray<Press['position']>) => {
                const box = node.getBoundingClientRect();
                return Array.map(points, ([x, y]) => {
                    const point = Point.normalized({ x, y }, box);
                    return [point.x, point.y] as const;
                });
            };
            const region = () => {
                const { area } = MutableRef.get(latest);
                return (area === undefined ? undefined : node.closest(area)) ?? node;
            };
            const canRecord = (event: Event) => {
                const { ignore = ":any-link, button, input, select, textarea, label, summary, :read-write, [role='button']" } = MutableRef.get(latest);
                const path = event.composedPath();
                const depth = path.indexOf(region());
                return depth !== -1 && !path.slice(0, depth).some((element) => element instanceof Element && element.matches(`:is(${ignore})`));
            };
            const follow = ({ pointerId, clientX, clientY, timeStamp }: PointerEvent, trail: NonNullable<(typeof Args.Type)['trail']>) => {
                const [x, y] = Option.getOrElse(MutableHashMap.get(trails, pointerId), () => [clientX, clientY] as const);
                const distance = Math.hypot(clientX - x, clientY - y);
                const share = trail.spacing / Math.max(distance, trail.spacing);
                const points = Array.makeBy(Math.floor(distance / trail.spacing) + 1, (index) => [x + (clientX - x) * share * index, y + (clientY - y) * share * index] as const);
                const trailPoints = points.slice(1);
                MutableHashMap.set(trails, pointerId, Array.lastNonEmpty(points));
                if (Array.isReadonlyArrayNonEmpty(trailPoints)) {
                    record(toLocalPoints(trailPoints), timeStamp, trail);
                }
            };
            const recordRepeats = (repeat: NonNullable<(typeof Args.Type)['repeat']>) => {
                const { interval, position } = repeat;
                const randomCoordinate = Random.nextBetween(-1, 1);
                const [nextPosition, clock] = position === undefined ? [Effect.all([randomCoordinate, randomCoordinate]), Schedule.jittered(Schedule.spaced(interval))] : [Effect.succeed(position), Schedule.spaced(interval)];
                return Stream.fromEffectSchedule(nextPosition, clock).pipe(
                    Stream.filter(() => getComputedStyle(node).getPropertyValue('--motion-ambient') !== 'paused'),
                    Stream.mapEffect((pressPosition) => Effect.sync(() => record([pressPosition], performance.now(), repeat))),
                );
            };
            const listen = <K extends keyof DocumentEventMap>(type: K, listener: (event: DocumentEventMap[K]) => void) => page.addEventListener(type, listener, { signal, capture: true, passive: true });
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    Record.keys(REST).forEach((name) => {
                        node.style.removeProperty(name);
                    });
                    node.toggleAttribute('data-press-held', false);
                }),
            );
            Record.toEntries(REST).forEach(([name, value]) => node.style.setProperty(name, value));
            change(identity);
            listen('pointerdown', (event) => {
                release(event);
                if (event.button === 0 && canRecord(event)) {
                    record(toLocalPoints([[event.clientX, event.clientY]]), event.timeStamp, { endTime: Infinity, pointerId: event.pointerId });
                }
            });
            listen('click', (event) => {
                const [control] = event.composedPath();
                if (event.detail === 0 && event.isTrusted && control instanceof Element && control.matches(':focus-visible') && canRecord(event)) {
                    const { left, top, width, height } = control.getBoundingClientRect();
                    record(toLocalPoints([[left + width / 2, top + height / 2]]), event.timeStamp);
                }
            });
            listen('pointermove', (event) => {
                const { trail } = MutableRef.get(latest);
                if (trail !== undefined && event.composedPath().includes(region())) {
                    follow(event, trail);
                }
            });
            listen('pointerleave', ({ target, pointerId }) => {
                if (target === region()) {
                    MutableHashMap.remove(trails, pointerId);
                }
            });
            listen('pointerup', release);
            listen('pointercancel', release);
            listen('contextmenu', release);
            page.defaultView?.addEventListener('blur', release, { signal });
            yield* changes.pipe(
                Stream.map((next) => MutableRef.setAndGet(latest, next).repeat),
                Stream.changes,
                Stream.switchMap((repeat) => (repeat === undefined ? Stream.empty : Stream.switchMap(HtmlMount.onScreen(node, {}), (isVisible) => (isVisible ? recordRepeats(repeat) : Stream.empty)))),
                Stream.runDrain,
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    );

const Presses = Object.assign(Mount.makeStream('Presses', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presses };
