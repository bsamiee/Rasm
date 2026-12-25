import { Duration, Effect, FiberHandle, Function, MutableRef, Option, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { attach } from '#/attach';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [VALUES] --------------------------------------------------------------------------

const GOLDEN = (1 + Math.sqrt(5)) / 2;

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Args = Schema.Struct({
    area: Schema.optionalKey(Schema.String),
    range: Schema.optionalKey(Positive),
    during: Schema.optionalKey(Schema.Literals(['hover', 'press', 'any'])),
    transition: Schema.optionalKey(Transition),
    leave: Schema.optionalKey(Transition),
    wander: Schema.optionalKey(Schema.Struct({ distance: Schema.optionalKey(Positive), cycle: Schema.optionalKey(Schema.Duration), after: Schema.optionalKey(Schema.Duration) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = attach<typeof Args.Type, never>(
    Effect.fnUntraced(function* ({ node, latest }) {
        const signal = yield* Effect.abortSignal;
        const frames = yield* HtmlSubscription.AnimationFrames;
        const schedule = yield* FiberHandle.makeRuntime<never>();
        const values = MutableRef.make(Record.map({ x: 0, y: 0, near: 0, present: 0 }, MotionValue.rest));
        const wandering = MutableRef.make(Option.none<number>());
        const drawing = MutableRef.make(Option.none<() => void>());
        const pace = MutableRef.make(MotionToken.transition(node, 'spatial'));
        const region = () => UndefinedOr.map(latest().area, (selector) => node.closest<HTMLElement>(selector)) ?? node;
        const over = (to: number, name: string) => {
            const { transition = MutableRef.get(pace), leave = transition } = latest();
            return to === 0 && (name === 'near' || name === 'present') ? leave : transition;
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
            const { x, y, near, present } = Record.map(MutableRef.get(values), (value) => value.sample(now));
            const rests = Option.isNone(since) && [x, y, near, present].every(({ settled }) => settled);
            const next = rests ? stop : Function.constVoid;
            Object.entries({ x: x.value, y: y.value, near: near.value, present: present.value, 'velocity-x': x.velocity, 'velocity-y': y.velocity }).forEach(([name, value]) => {
                node.style.setProperty(`--pointer-${name}`, `${value}`);
            });
            next();
        };
        const aim = (now: number, target: Partial<Readonly<Record<'x' | 'y' | 'near' | 'present', number>>>) => {
            MutableRef.update(
                values,
                Record.map((value, name) => {
                    const { [name]: to = value.to } = target;
                    return value.retarget(to, now, over(to, name));
                }),
            );
            MutableRef.update(
                drawing,
                Option.orElseSome(() => frames.listen(draw)),
            );
        };
        const wander = (now: number, since: number) => {
            const { distance = 0.6, cycle = Duration.seconds(17) } = latest().wander ?? {};
            const turn = (2 * Math.PI * (now - since)) / Duration.toMillis(cycle);
            const wave = (rate: number) => (distance * (Math.sin(turn * rate) + Math.sin(turn * rate * GOLDEN))) / 2;
            aim(now, { x: wave(1), y: wave(Math.sqrt(GOLDEN)) });
        };
        const wait = (isSeen = true) => {
            const { after = Duration.millis(1200) } = latest().wander ?? {};
            const start = Effect.sync(() => {
                MutableRef.set(wandering, Option.some(frames.now()));
                aim(frames.now(), {});
            });
            MutableRef.set(wandering, Option.none());
            schedule(isSeen && latest().wander !== undefined ? Effect.delay(start, after) : Effect.void);
        };
        const fade = () => {
            aim(frames.now(), { near: 0, present: 0 });
            wait();
        };
        const arrive = (clientX: number, clientY: number) => {
            const now = frames.now();
            const { left, top, width, height } = node.getBoundingClientRect();
            const { range = Math.hypot(width, height) / 2, wander: wanders } = latest();
            const place = { x: (2 * (clientX - left)) / width - 1, y: (2 * (clientY - top)) / height - 1 };
            const { present } = MutableRef.get(values);
            const appears = wanders === undefined && present.sample(now).value === 0;
            MutableRef.update(pace, (held) => (Option.isNone(MutableRef.get(drawing)) ? MotionToken.transition(node, 'spatial') : held));
            MutableRef.update(values, (held) => (appears ? { ...held, ...Record.map(place, MotionValue.rest) } : held));
            aim(now, { ...place, near: Math.max(0, 1 - Math.hypot(place.x * width, place.y * height) / (2 * range)), present: 1 });
            wait();
        };
        const move = ({ clientX, clientY, currentTarget, pointerType, buttons }: PointerEvent) => {
            const { during = 'any' } = latest();
            const hover = pointerType !== 'touch';
            const press = buttons > 0;
            if (currentTarget === region() && { hover, press, any: hover || press }[during] && MotionToken.hasTravel(node)) {
                arrive(clientX, clientY);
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
                arrive(x + width / 2, y + height / 2);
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
            Stream.runForEach((isSeen) => Effect.sync(() => wait(isSeen))),
            Effect.forkScoped({ startImmediately: true }),
        );
        node.ownerDocument.defaultView?.addEventListener('blur', fade, { signal });
        draw(frames.now());
        return () => {
            const heard = region();
            heard.addEventListener('pointerdown', move, { signal });
            heard.addEventListener('pointermove', move, { signal });
            heard.addEventListener('pointerup', lift, { signal });
            heard.addEventListener('pointerleave', fade, { signal });
            heard.addEventListener('focusin', focus, { signal });
            heard.addEventListener('focusout', blur, { signal });
        };
    }),
);

const PointerPosition = Object.assign(Mount.makeStream('PointerPosition', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PointerPosition };
