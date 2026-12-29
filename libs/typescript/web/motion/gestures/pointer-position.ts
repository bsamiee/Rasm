import { Point } from '@rasm/web-interaction/point';
import { Duration, Effect, FiberHandle, MutableRef, Option, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { attach } from '#/attach';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [VALUES] --------------------------------------------------------------------------

const GOLDEN_RATIO = (1 + Math.sqrt(5)) / 2;

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Args = Schema.Struct({
    area: Schema.optionalKey(Schema.String),
    range: Schema.optionalKey(Positive),
    during: Schema.optionalKey(Schema.Literals(['hover', 'press', 'any'])),
    transition: Schema.optionalKey(Transition),
    exitTransition: Schema.optionalKey(Transition),
    wander: Schema.optionalKey(Schema.Struct({ distance: Schema.optionalKey(Positive), period: Schema.optionalKey(Schema.Duration), delay: Schema.optionalKey(Schema.Duration) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = attach<typeof Args.Type, never>(
    Effect.fnUntraced(function* ({ node, latest }) {
        const signal = yield* Effect.abortSignal;
        const frames = yield* HtmlSubscription.AnimationFrames;
        const schedule = yield* FiberHandle.makeRuntime<never>();
        const values = MutableRef.make(Record.map({ x: 0, y: 0, proximity: 0, presence: 0 }, MotionValue.rest));
        const wandering = MutableRef.make(Option.none<number>());
        const drawing = MutableRef.make(Option.none<() => void>());
        const pace = MutableRef.make(MotionToken.transition(node, 'spatial'));
        const region = () => UndefinedOr.map(latest().area, (selector) => node.closest<HTMLElement>(selector)) ?? node;
        const transitionOf = (to: number, name: string) => {
            const { transition = MutableRef.get(pace), exitTransition = transition } = latest();
            return to === 0 && (name === 'proximity' || name === 'presence') ? exitTransition : transition;
        };
        const stop = () => {
            drawing.pipe(
                MutableRef.getAndSet(Option.none()),
                Option.map((end) => end()),
            );
        };
        const draw = (now: number) => {
            const since = MutableRef.updateAndGet(
                wandering,
                Option.filter(() => MotionToken.hasTravel(node)),
            );
            Option.map(since, (start) => wander(now, start));
            const { x, y, proximity, presence } = Record.map(MutableRef.get(values), (value) => value.sample(now));
            const isSettled = Option.isNone(since) && [x, y, proximity, presence].every(({ settled }) => settled);

            Object.entries({ x: x.value, y: y.value, proximity: proximity.value, presence: presence.value, 'velocity-x': x.velocity, 'velocity-y': y.velocity }).forEach(([name, value]) => {
                node.style.setProperty(`--pointer-${name}`, `${value}`);
            });
            (isSettled ? stop : undefined)?.();
        };
        const retarget = (now: number, target: Partial<Readonly<Record<'x' | 'y' | 'proximity' | 'presence', number>>>) => {
            MutableRef.update(
                values,
                Record.map((value, name) => {
                    const { [name]: to = value.to } = target;
                    return value.retarget(to, now, transitionOf(to, name));
                }),
            );
            MutableRef.update(
                drawing,
                Option.orElseSome(() => frames.listen(draw)),
            );
        };
        const wander = (now: number, since: number) => {
            const { distance = 0.6, period = Duration.seconds(17) } = latest().wander ?? {};
            const turn = (2 * Math.PI * (now - since)) / Duration.toMillis(period);
            const wave = (rate: number) => (distance * (Math.sin(turn * rate) + Math.sin(turn * rate * GOLDEN_RATIO))) / 2;
            retarget(now, { x: wave(1), y: wave(Math.sqrt(GOLDEN_RATIO)) });
        };
        const scheduleWander = (isSeen = true) => {
            const { delay = Duration.millis(1200) } = latest().wander ?? {};
            const start = Effect.sync(() => {
                MutableRef.set(wandering, Option.some(frames.now()));
                retarget(frames.now(), {});
            });
            MutableRef.set(wandering, Option.none());
            schedule(isSeen && latest().wander !== undefined ? Effect.delay(start, delay) : Effect.void);
        };
        const fade = () => {
            retarget(frames.now(), { proximity: 0, presence: 0 });
            scheduleWander();
        };
        const moveTo = (clientX: number, clientY: number) => {
            const now = frames.now();
            const box = node.getBoundingClientRect();
            const { width, height } = box;
            const { range = Math.hypot(width, height) / 2, wander: wanders } = latest();
            const place = Point.normalized({ x: clientX, y: clientY }, box);
            const { presence } = MutableRef.get(values);
            const isEntering = wanders === undefined && presence.sample(now).value === 0;
            MutableRef.update(pace, (previousTransition) => (Option.isNone(MutableRef.get(drawing)) ? MotionToken.transition(node, 'spatial') : previousTransition));
            MutableRef.update(values, (previousValues) => (isEntering ? { ...previousValues, ...Record.map(place, MotionValue.rest) } : previousValues));
            retarget(now, { ...place, proximity: Math.max(0, 1 - Math.hypot(place.x * width, place.y * height) / (2 * range)), presence: 1 });
            scheduleWander();
        };
        const move = ({ clientX, clientY, pointerType, buttons }: PointerEvent) => {
            const { during = 'any' } = latest();
            const hover = pointerType !== 'touch';
            const press = buttons > 0;
            if ({ hover, press, any: hover || press }[during] && MotionToken.hasTravel(node)) {
                moveTo(clientX, clientY);
            }
        };
        const lift = () => {
            if (latest().during === 'press') {
                fade();
            }
        };
        const focus = ({ target }: FocusEvent) => {
            if (target instanceof Element && target.matches(':focus-visible') && MotionToken.hasTravel(node)) {
                const { x, y, width, height } = target.getBoundingClientRect();
                moveTo(x + width / 2, y + height / 2);
            }
        };
        const blur = ({ relatedTarget }: FocusEvent) => {
            if (!(relatedTarget instanceof Node) || !region().contains(relatedTarget)) {
                fade();
            }
        };
        yield* Effect.addFinalizer(() => Effect.sync(stop));
        yield* HtmlMount.onScreen(node, {}).pipe(
            Stream.prepend([true]),
            Stream.changes,
            Stream.runForEach((isSeen) => Effect.sync(() => scheduleWander(isSeen))),
            Effect.forkScoped({ startImmediately: true }),
        );
        node.ownerDocument.defaultView?.addEventListener('blur', fade, { signal });
        draw(frames.now());
        const listen = (area: HTMLElement, previous?: AbortController) => {
            previous?.abort();
            const controller = new AbortController();
            const options = { signal: AbortSignal.any([signal, controller.signal]) };
            area.addEventListener('pointerdown', move, options);
            area.addEventListener('pointermove', move, options);
            area.addEventListener('pointerup', lift, options);
            area.addEventListener('pointerleave', fade, options);
            area.addEventListener('focusin', focus, options);
            area.addEventListener('focusout', blur, options);
            return { area, controller };
        };
        const binding = MutableRef.make(listen(region()));
        return () => {
            const area = region();
            MutableRef.update(binding, (previous) => (previous.area === area ? previous : listen(area, previous.controller)));
        };
    }),
);

const PointerPosition = Object.assign(Mount.makeStream('PointerPosition', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PointerPosition };
