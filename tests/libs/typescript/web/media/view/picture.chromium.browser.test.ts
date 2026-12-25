import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import '@rasm/web-media/view/picture.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import type { CDPSession } from '@vitest/browser-playwright';
import { Array, Effect, MutableHashMap, MutableRef, Option } from 'effect';
import { cdp, page } from 'vitest/browser';
import { PictureCases } from '#/view/picture.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const pictures = Effect.gen(function* () {
    const session: CDPSession = cdp();
    const send = <Method extends Parameters<CDPSession['send']>[0]>(...call: Parameters<typeof session.send<Method>>) => Effect.promise(() => session.send(...call));
    const waiting = MutableHashMap.empty<string, string>();
    const asked = MutableRef.make<readonly string[]>([]);
    const pause = ({ requestId, request: { url } }: { readonly requestId: string; readonly request: { readonly url: string } }) => {
        const name = new URL(url).pathname.slice(1);
        MutableRef.update(asked, Array.append(name));
        MutableHashMap.set(waiting, name, requestId);
    };
    const held = (name: string) =>
        Effect.sync(() => {
            const request = MutableHashMap.get(waiting, name);
            MutableHashMap.remove(waiting, name);
            return request;
        }).pipe(Effect.delay('10 millis'), Effect.repeat({ until: Option.isSome }), Effect.flatMap(Effect.fromOption));
    yield* Effect.acquireRelease(
        Effect.andThen(
            Effect.sync(() => session.on('Fetch.requestPaused', pause)),
            send('Fetch.enable', { patterns: [{ urlPattern: 'https://pictures.test/*' }] }),
        ),
        () =>
            Effect.andThen(
                Effect.sync(() => session.off('Fetch.requestPaused', pause)),
                send('Fetch.disable'),
            ),
    );
    return {
        asked: () => MutableRef.get(asked),
        answer: (name: string) =>
            Effect.flatMap(held(name), (requestId) =>
                send('Fetch.fulfillRequest', { requestId, responseCode: 200, responseHeaders: [{ name: 'content-type', value: 'image/svg+xml' }], body: btoa(`<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160"><rect width="240" height="160" fill="${name}"/></svg>`) }),
            ),
        refuse: (name: string) => Effect.flatMap(held(name), (requestId) => send('Fetch.failRequest', { requestId, errorReason: 'InternetDisconnected' })),
        connection: (offline: boolean) => send('Network.overrideNetworkState', { offline, latency: 0, downloadThroughput: -1, uploadThroughput: -1 }),
    };
});

const facade = page.getByRole('img', { name: 'Courtyard facade' });

const drawn = Effect.suspend(() => Effect.map(pixelsOf(facade.element()), (pixels) => pixels.at(120, 80)));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: PictureCases.retained, first: 'teal', next: 'orange', meanwhile: [0, 128, 128], after: [255, 165, 0] },
    { state: PictureCases.replaced, first: 'navy', next: 'gold', meanwhile: [200, 200, 200], after: [255, 215, 0] },
] as const)(
    'paints $meanwhile over $first while $next loads, then $next',
    Effect.fnUntraced(function* ({ state, first, next, meanwhile, after }) {
        const { answer } = yield* pictures;
        const { reads } = yield* openCase(state);
        yield* answer(first);
        yield* reads('Heard', 'Loaded');
        yield* Effect.promise(() => page.getByRole('button', { name: 'Show the edited version' }).click());
        yield* reads('Heard', 'Loaded Reloaded');

        assert.deepStrictEqual(yield* drawn, meanwhile);

        yield* answer(next);
        yield* reads('Heard', 'Loaded Reloaded Loaded');

        assert.deepStrictEqual(yield* drawn, after);
    }),
);

it.live(
    'loads a picture that failed again once the connection returns, and at no other time',
    Effect.fnUntraced(function* () {
        const { answer, asked, connection, refuse } = yield* pictures;
        const { reads } = yield* openCase(PictureCases.interrupted);
        yield* refuse('purple');
        yield* Effect.promise(() => expect.element(page.getByRole('status').getByText('Courtyard facade', { exact: true })).toBeVisible());
        yield* connection(true);
        yield* Effect.addFinalizer(() => connection(false));

        assert.deepStrictEqual(asked(), ['purple']);

        yield* connection(false);
        yield* reads('Heard', 'FailedLoad Reloaded');
        yield* answer('purple');
        yield* reads('Heard', 'FailedLoad Reloaded Loaded');

        assert.deepStrictEqual(
            [asked(), yield* drawn],
            [
                ['purple', 'purple'],
                [128, 0, 128],
            ],
        );
    }),
);
