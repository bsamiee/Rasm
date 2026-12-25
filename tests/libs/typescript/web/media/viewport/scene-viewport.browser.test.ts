import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { SceneViewport } from '@rasm/web-media/viewport/scene-viewport';
import { Cause, Effect, Logger, Queue } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { Scene } from 'three/webgpu';
import { expect, vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { SceneViewportCases } from '#/viewport/scene-viewport.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const withoutGraphics = Effect.acquireRelease(
    Effect.sync(() => {
        const { getContext } = HTMLCanvasElement.prototype;
        return vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockImplementation(function open(this: HTMLCanvasElement, ...request: Parameters<typeof getContext>) {
            return request[0] === 'webgl2' ? null : Reflect.apply(getContext, this, request);
        });
    }),
    (spy) => Effect.sync(() => spy.mockRestore()),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'names the model a browser without graphics cannot show, links its file, and tries again when asked',
    Effect.fnUntraced(function* () {
        const warned = yield* Queue.unbounded<string>();
        yield* withoutGraphics;
        const { container } = yield* Effect.provide(openCase(SceneViewportCases.failing), Logger.layer([Logger.make(({ cause }) => Queue.offerUnsafe(warned, Cause.pretty(cause)))]));
        const failure = page.getByRole('status');
        yield* Effect.promise(() => expect.element(failure, { timeout: 20_000 }).toMatchTextContent(/^Broken model\s*Model failed to load/v));
        assert.match(yield* Queue.take(warned), /WebMediaError/v);
        assert.match(page.getByRole('link', { name: 'Open original file' }).element().getAttribute('href') ?? '', /^data:model/v);
        assert.isNull(container.querySelector('canvas'));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Try again' })));

        assert.match(yield* Queue.take(warned), /WebMediaError/v);
        yield* Effect.promise(() => expect.element(failure).toBeVisible());
    }),
);

it.effect(
    'compares a scene by what it is, without reading what it holds',
    Effect.fnUntraced(function* () {
        const warned = yield* Queue.unbounded<string>();
        yield* withoutGraphics;
        const read = vi.fn<() => number>(() => 1);
        const scene = Object.assign(new Scene(), { userData: Object.defineProperty({}, 'weight', { enumerable: true, get: read }) });
        const props = (alt: string) => ({ source: SceneViewport.Source.cases.Scene.make({ scene }), alt });
        const container = yield* attachElement('main');
        const root = yield* Effect.provide(BrowserHost.mountEffect(SceneViewport, props('First'), container, { head: false }), Logger.layer([Logger.make(({ cause }) => Queue.offerUnsafe(warned, Cause.pretty(cause)))]));
        yield* Queue.take(warned);
        root.setProps(props('Second'));
        yield* Effect.promise(() => expect.element(page.getByText('Second')).toBeVisible());

        assert.strictEqual(read.mock.calls.length, 0);
    }),
);
