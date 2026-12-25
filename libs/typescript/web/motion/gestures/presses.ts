import { Array, Duration, Effect, FiberSet, flow, identity, MutableHashMap, MutableRef, Number, Option, Random, Record, Schedule, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const REST = { '--press-progress': '1', '--press-x': '0', '--press-y': '0', '--presses': '0' };

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Options = Schema.Struct({
    within: Schema.optionalKey(Schema.String),
    except: Schema.optionalKey(Schema.String),
    limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    lifetime: Schema.optionalKey(Schema.Duration),
    progress: Schema.optionalKey(Schema.Duration),
    trail: Schema.optionalKey(Schema.Struct({ spacing: Positive, strength: Schema.optionalKey(Positive) })),
    repeat: Schema.optionalKey(Schema.Struct({ every: Schema.Duration, at: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])), strength: Schema.optionalKey(Positive) })),
});

interface Press {
    readonly at: readonly [x: number, y: number];
    readonly began: number;
    readonly ended: number;
    readonly strength: number;
    readonly pointerId: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const signal = yield* Effect.abortSignal;
            const schedule = yield* FiberSet.makeRuntime();
            const page = node.ownerDocument;
            const latest = MutableRef.make(args);
            const alive = MutableRef.make<readonly Press[]>([]);
            const trails = MutableHashMap.empty<number, Press['at']>();
            const change = (step: (presses: readonly Press[]) => readonly Press[], until = Infinity) => {
                const { limit = 8, lifetime = Duration.seconds(4) } = MutableRef.get(latest);
                const presses = MutableRef.updateAndGet(
                    alive,
                    flow(
                        step,
                        Array.sortWith(({ ended }) => ended, Number.Order),
                        Array.takeRight(limit),
                    ),
                );
                const numbers = presses.flatMap(({ at, began, ended, strength }) => [...at, began / 1000, ended === Infinity ? -1 : ended / 1000, strength]);
                node.style.setProperty('--presses', numbers.join(' ') || REST['--presses']);
                Object.assign(node.dataset, { pressHeld: presses.some(({ ended }) => ended === Infinity) });
                schedule(
                    until < Infinity
                        ? Effect.delay(
                              Effect.sync(() => change(Array.filter(({ ended }) => ended > until))),
                              lifetime,
                          )
                        : Effect.void,
                );
            };
            const record = (places: Array.NonEmptyReadonlyArray<Press['at']>, began: number, { ended = began, strength = 1, pointerId = -1 }: Partial<Press> = {}) => {
                if (node.checkVisibility() && MotionToken.hasTravel(node)) {
                    const { progress } = MutableRef.get(latest);
                    const [x, y] = Array.lastNonEmpty(places);
                    change(Array.appendAll(places.map((at) => ({ at, began, ended, strength, pointerId }))), ended);
                    node.style.setProperty('--press-x', `${x}`);
                    node.style.setProperty('--press-y', `${y}`);
                    if (progress !== undefined) {
                        node.animate({ '--press-progress': ['0', '1'] }, Duration.toMillis(progress));
                    }
                }
            };
            const lift = (event: Event) => {
                const lifts = ({ ended, pointerId }: Press) => ended === Infinity && (!(event instanceof PointerEvent) || event.pointerId === pointerId);
                if (MutableRef.get(alive).some(lifts)) {
                    change(
                        Array.map((press) => (lifts(press) ? { ...press, ended: event.timeStamp } : press)),
                        event.timeStamp,
                    );
                }
            };
            const locate = (points: Array.NonEmptyReadonlyArray<Press['at']>) => {
                const { left, top, width, height } = node.getBoundingClientRect();
                return Array.map(points, ([x, y]) => [(2 * (x - left)) / width - 1, (2 * (y - top)) / height - 1] as const);
            };
            const area = () => {
                const { within } = MutableRef.get(latest);
                return (within === undefined ? undefined : node.closest(within)) ?? node;
            };
            const lands = (event: Event) => {
                const { except = ":any-link, button, input, select, textarea, label, summary, :read-write, [role='button']" } = MutableRef.get(latest);
                const path = event.composedPath();
                const depth = path.indexOf(area());
                return depth !== -1 && !path.slice(0, depth).some((element) => element instanceof Element && element.matches(`:is(${except})`));
            };
            const follow = ({ pointerId, clientX, clientY, timeStamp }: PointerEvent, trail: NonNullable<(typeof Options.Type)['trail']>) => {
                const [x, y] = Option.getOrElse(MutableHashMap.get(trails, pointerId), () => [clientX, clientY] as const);
                const away = Math.hypot(clientX - x, clientY - y);
                const share = trail.spacing / Math.max(away, trail.spacing);
                const way = Array.makeBy(Math.floor(away / trail.spacing) + 1, (index) => [x + (clientX - x) * share * index, y + (clientY - y) * share * index] as const);
                const shed = way.slice(1);
                MutableHashMap.set(trails, pointerId, Array.lastNonEmpty(way));
                if (Array.isReadonlyArrayNonEmpty(shed)) {
                    record(locate(shed), timeStamp, trail);
                }
            };
            const pulses = (repeat: NonNullable<(typeof Options.Type)['repeat']>) => {
                const { every, at } = repeat;
                const chance = Random.nextBetween(-1, 1);
                const [place, clock] = at === undefined ? [Effect.all([chance, chance]), Schedule.jittered(Schedule.spaced(every))] : [Effect.succeed(at), Schedule.spaced(every)];
                return Stream.fromEffectSchedule(place, clock).pipe(
                    Stream.filter(() => getComputedStyle(node).getPropertyValue('--motion-ambient') !== 'paused'),
                    Stream.mapEffect((found) => Effect.sync(() => record([found], performance.now(), repeat))),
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
                lift(event);
                if (event.button === 0 && lands(event)) {
                    record(locate([[event.clientX, event.clientY]]), event.timeStamp, { ended: Infinity, pointerId: event.pointerId });
                }
            });
            listen('click', (event) => {
                const [control] = event.composedPath();
                if (event.detail === 0 && event.isTrusted && control instanceof Element && control.matches(':focus-visible') && lands(event)) {
                    const { left, top, width, height } = control.getBoundingClientRect();
                    record(locate([[left + width / 2, top + height / 2]]), event.timeStamp);
                }
            });
            listen('pointermove', (event) => {
                const { trail } = MutableRef.get(latest);
                if (trail !== undefined && event.composedPath().includes(area())) {
                    follow(event, trail);
                }
            });
            listen('pointerleave', ({ target, pointerId }) => {
                if (target === area()) {
                    MutableHashMap.remove(trails, pointerId);
                }
            });
            listen('pointerup', lift);
            listen('pointercancel', lift);
            listen('contextmenu', lift);
            page.defaultView?.addEventListener('blur', lift, { signal });
            yield* changes.pipe(
                Stream.map((next) => MutableRef.setAndGet(latest, next).repeat),
                Stream.changes,
                Stream.switchMap((repeat) => (repeat === undefined ? Stream.empty : Stream.switchMap(HtmlMount.onScreen(node, {}), (seen) => (seen ? pulses(repeat) : Stream.empty)))),
                Stream.runDrain,
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    );

const Presses = Object.assign(Mount.makeStream('Presses', { args: Options }, stream), { Options, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presses };
