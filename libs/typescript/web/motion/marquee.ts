import { Array, Duration, Effect, Function, MutableRef, Number, Schema, Stream } from 'effect';
import { Mount, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Length = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const Props = Schema.Struct({
    speed: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    pause: Schema.optionalKey(Schema.Duration),
    gap: Schema.optionalKey(Length),
    fade: Schema.optionalKey(Length),
    axis: Schema.optionalKey(Schema.Literals(['inline', 'block'])),
    travel: Schema.optionalKey(Schema.Literals(['wrap', 'bounce'])),
    reverse: Schema.optionalKey(Schema.Boolean),
    trigger: Schema.optionalKey(Schema.Literals(['automatic', 'hover', 'none'])),
    overflow: Schema.optionalKey(Schema.Boolean),
});

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });

const Round = Schema.Struct({ axis: Schema.Literals(['inline', 'block']), cycle: Schema.Finite, rest: Schema.Finite, crossing: Schema.Finite, distance: Schema.Finite, reverse: Schema.Boolean });

const Message = UiSchema.TaggedEnum({ Framed: { size: Size }, Filled: { size: Size } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const BorderBox = Mount.makeStream('MarqueeBorderBox', {}, (node: HTMLElement) => HtmlMount.size(node).pipe(Stream.map(() => ({ width: node.offsetWidth, height: node.offsetHeight }))));

const seek = (track: HTMLElement, item: Element, { axis, rest, crossing, distance, reverse }: typeof Round.Type) => {
    const span = (node: Element) => {
        const { left, top, right, width, height } = node.getBoundingClientRect();
        const inline = getComputedStyle(track).direction === 'rtl' ? -right : left;
        return axis === 'inline' ? { start: inline, size: width } : { start: top, size: height };
    };
    const trackSpan = span(track);
    const itemSpan = span(item);
    const frameSpan = span(track.parentElement ?? track);
    const isInside = itemSpan.start >= frameSpan.start && itemSpan.start + itemSpan.size <= frameSpan.start + frameSpan.size;
    const centeredPosition = itemSpan.start - trackSpan.start - (frameSpan.size - itemSpan.size) / 2;
    const position = Number.clamp(centeredPosition, { minimum: 0, maximum: distance });
    const share = reverse ? 1 - position / distance : position / distance;
    track.getAnimations().forEach((animation) => {
        Object.assign(animation, isInside ? {} : { currentTime: 1000 * (rest + share * crossing) });
    });
};

const Track = Mount.makeStream('MarqueeTrack', { args: Round.fields }, (node: HTMLElement, args, changes) =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const signal = yield* Effect.abortSignal;
            const latest = MutableRef.make(args);
            node.addEventListener(
                'focusin',
                ({ target }) => {
                    if (target instanceof Element && target.matches(':focus-visible')) {
                        seek(node, target, MutableRef.get(latest));
                    }
                },
                { signal },
            );
            yield* changes.pipe(
                Stream.runForEach((next) =>
                    Effect.sync(() => {
                        const { cycle } = MutableRef.getAndSet(latest, next);
                        const scale = cycle > 0 && next.cycle > 0 ? next.cycle / cycle : 1;
                        node.getAnimations().forEach((animation) => {
                            Object.assign(animation, { currentTime: globalThis.Number(animation.currentTime) * scale });
                        });
                    }),
                ),
                Effect.forkScoped,
            );
        }),
    ),
);

const Copy = Mount.makeStream('MarqueeCopy', {}, (node: HTMLElement) =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const signal = yield* Effect.abortSignal;
            const skip = () =>
                node.querySelectorAll<HTMLElement>(`:is(a[href], button, input, select, textarea, summary, iframe, [contenteditable], [tabindex]):not([tabindex="-1"])`).forEach((element) => {
                    element.setAttribute('tabindex', '-1');
                });
            skip();
            node.addEventListener('mousedown', (event) => event.preventDefault(), { signal });
            yield* Renderer.onFlush({ after: skip });
        }),
    ),
);

const Marquee = Object.assign(
    Html.component({ name: 'Marquee', props: Props, model: Schema.Struct({ frame: Size, content: Size }), message: Message }).make({
        init: () => ({ frame: { width: 0, height: 0 }, content: { width: 0, height: 0 } }),
        update: { Framed: ($, { size }) => $.evolve({ frame: size }), Filled: ($, { size }) => $.evolve({ content: size }) },
        parts: (p, model) => {
            const { speed = 32, pause = Duration.zero, gap = 0, fade = 0, axis = 'inline', travel = 'wrap', reverse = false, trigger = 'automatic', overflow = travel === 'bounce' } = p.props;
            const side = axis === 'inline' ? 'width' : 'height';
            const frame = model.frame[side];
            const content = model.content[side];
            const wraps = travel === 'wrap';
            const distance = wraps ? content + gap : content - frame;
            const runs = trigger !== 'none' && content > 0 && (!overflow || content - frame > 1);
            const count = runs && wraps ? Math.ceil(frame / distance) + 1 : 1;
            const rest = Duration.toSeconds(pause);
            const crossing = distance / speed;
            const cycle = (rest + crossing) * (wraps ? 1 : 2);
            const stop = (place: number, seconds: number) => `${place} ${(100 * seconds) / cycle}%`;
            const back = wraps ? ['1'] : [stop(1, rest + crossing), stop(1, 2 * rest + crossing), '0'];
            const moving = {
                [`--marquee-${axis}`]: wraps ? `calc((100% + ${gap}px) / ${count})` : `calc(100% - ${frame}px)`,
                '--marquee-duration': `${cycle}s`,
                '--marquee-easing': `linear(0, ${[stop(0, rest), ...back].join(', ')})`,
                '--marquee-fade': `${Math.min(fade, frame / 2)}px`,
                '--marquee-direction': reverse ? 'reverse' : 'normal',
            };
            return {
                copies: Array.makeBy(count, Function.identity),
                root: p.part(Html.containerTags, (b) =>
                    b
                        .attrs({ class: 'part-root part-Marquee-root', 'data-axis': axis, 'data-trigger': runs ? trigger : 'none' })
                        .style({ '--marquee-gap': `${gap}px`, ...(runs && moving) })
                        .onMount(HtmlMount.Size().pipe(Mount.map((size) => Message.Framed({ size })))),
                ),
                track: p.part(Html.containerTags, (b) => b.class('part-track', 'part-Marquee-track').onMount(Track({ axis, cycle: runs ? cycle : 0, rest, crossing, distance, reverse }))),
                copy: p.part(Html.containerTags, (b, index: number) => (index === 0 ? b.onMount(BorderBox().pipe(Mount.map((size) => Message.Filled({ size })))) : b.attr('aria-hidden', 'true').onMount(Copy()))),
            };
        },
    }),
    { Props },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Marquee };
