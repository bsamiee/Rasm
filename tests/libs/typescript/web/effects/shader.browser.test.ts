import '@rasm/web-effects/styles/effects.css';
import { assert, it, vi } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Paint } from '@rasm/web-effects/paint';
import { Noise } from '@rasm/web-effects/programs/noise';
import { Picture } from '@rasm/web-effects/programs/picture';
import { RenderingContext } from '@rasm/web-effects/rendering-context';
import { Shader } from '@rasm/web-effects/shader';
import { Array, Effect, Function, Latch, Logger, Queue, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';

// --- [FIXTURES] ------------------------------------------------------------------------

const beneath = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='320' height='256'><rect width='320' height='256' fill='#00f'/></svg>")}`;

const Hero = Html.component({ name: 'Hero', props: Schema.Struct({ look: Shader, pictures: Schema.Array(Schema.String) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.section
            .style({ display: 'grid', inlineSize: '320px', blockSize: '256px' })
            .children(h.img.attrs({ src: beneath, alt: '' }).style({ gridArea: '1 / 1' }), h.h1.style({ gridArea: '1 / 1', placeSelf: 'center' }).children('Harbour Library'), Shader.view(h, h.props.look, ...h.props.pictures.map((src) => h.img.attrs({ src, alt: '' })))),
});

const lost = (context: WebGL2RenderingContext | null) => {
    vi.spyOn(WebGL2RenderingContext.prototype, 'linkProgram').mockImplementation(() => {
        context?.getExtension('WEBGL_lose_context')?.loseContext();
    });
    return context;
};

const whole = { first: Function.identity<WebGL2RenderingContext | null>, later: Function.identity<WebGL2RenderingContext | null>, program: Noise, pictures: [], says: 0 };

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(
    Array.cartesianWith(
        [
            { ...whole, fails: 'its context is refused', first: Function.constNull, later: Function.constNull },
            { ...whole, fails: 'its context is lost', first: lost, later: Function.constNull },
            { ...whole, fails: 'its program is refused', program: { ...Noise, passes: Noise.passes.map((pass) => ({ ...pass, fragment: '#version 300 es\nrefused();' })) }, says: 1 },
            { ...whole, fails: 'its picture never arrives', program: Picture, pictures: ['data:image/png;base64,AAAA'] },
        ],
        [
            { stands: 'the picture beneath it', fallback: [], color: [0, 0, 255] as const },
            { stands: 'its fallback', fallback: [Paint.Solid({ color: 'success-fill' })], color: [0, 255, 0] as const },
        ],
        (failure, ground) => ({ ...failure, ...ground }),
    ),
)(
    'leaves the headline and $stands where $fails',
    Effect.fnUntraced(
        function* ({ first, later, program, pictures, says, fallback, color }) {
            const { getContext } = OffscreenCanvas.prototype;
            const draws = new OffscreenCanvas(1, 1).getContext('webgl2') !== null;
            const answer = vi.fn<typeof lost>(later).mockImplementationOnce(first);
            vi.spyOn(OffscreenCanvas.prototype, 'getContext').mockImplementation(function open(this: OffscreenCanvas, ...request: Parameters<typeof getContext>) {
                const context = Reflect.apply(getContext, this, request);
                return context === null || context instanceof WebGL2RenderingContext ? answer(context) : context;
            });
            const logged = yield* Queue.unbounded<unknown>();
            yield* attachElement('style', { textContent: ':root { --color-success-fill: rgb(0 255 0); }' });
            const page = yield* attachElement('main');
            yield* BrowserHost.mountEffect(Hero, { pictures, look: Shader.make({ program, fallback, stack: 'over', speed: 0 }) }, page, { head: false }).pipe(Effect.provide(Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(logged, message))])));
            yield* Effect.sleep('500 millis');
            assert.strictEqual(page.querySelector('h1')?.textContent, 'Harbour Library');
            assert.deepStrictEqual((yield* pixelsOf(page.querySelector('section') ?? page)).at(20, 20), color);
            assert.strictEqual(yield* Queue.size(logged), draws ? says : 0);
        },
        Effect.provide(RenderingContext.layer),
        Effect.scoped,
    ),
);

it.live(
    'ends without an error where its page closes while a program compiles',
    Effect.fnUntraced(function* () {
        const failed = yield* Queue.unbounded<unknown>();
        const compiling = yield* Latch.make(false);
        const draws = new OffscreenCanvas(1, 1).getContext('webgl2') !== null;
        const signal = yield* Effect.abortSignal;
        globalThis.addEventListener(
            'unhandledrejection',
            ({ reason }) => {
                Queue.offerUnsafe(failed, reason);
            },
            { signal },
        );
        const { linkProgram } = WebGL2RenderingContext.prototype;
        vi.spyOn(WebGL2RenderingContext.prototype, 'linkProgram').mockImplementation(function link(this: WebGL2RenderingContext, program) {
            Reflect.apply(linkProgram, this, [program]);
            compiling.openUnsafe();
        });
        const page = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Hero, { pictures: [], look: Shader.make({ program: Noise }) }, page, { head: false }).pipe(Effect.andThen(draws ? compiling.await : Effect.void), Effect.provide(RenderingContext.layer), Effect.scoped);
        yield* Effect.sleep('300 millis');
        assert.strictEqual(yield* Queue.size(failed), 0);
    }, Effect.scoped),
);
