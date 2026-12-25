import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Announcer } from '@rasm/web-ui/announcer';
import { Duration, Effect } from 'effect';
import { BrowserHost } from 'effect/ui/html';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'says every announcement in the region of its urgency, one said twice both times, and of those that wait only the last',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Announcer, {}, container, { head: false });
        const readTexts = (live: string) => [...container.querySelectorAll(`[aria-live='${live}'] > *`)].map((element) => element.textContent);
        yield* Effect.forEach(
            [
                { text: '1 result', delay: Duration.millis(20) },
                { text: '12 results', delay: Duration.millis(20) },
            ],
            (announcement) => Announcer.say(announcement).effect,
        );
        yield* Effect.promise(() => expect.poll(() => readTexts('polite')).toStrictEqual(['12 results']));
        yield* Effect.forEach([{ text: 'Saved' }, { text: 'Upload failed', urgent: true }, { text: 'Saved' }], (announcement) => Announcer.say(announcement).effect);

        yield* Effect.promise(() => expect.poll(() => readTexts('polite')).toStrictEqual(['12 results', 'Saved', 'Saved']));
        assert.deepStrictEqual(readTexts('assertive'), ['Upload failed']);
    }),
);

it.live(
    'says what happened behind another window once the page is seen again',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Announcer, {}, container, { head: false });
        const element = () => [...container.querySelectorAll('[aria-live] > *')].map(({ textContent }) => textContent);
        yield* Effect.addFinalizer(() => Effect.sync(() => Reflect.deleteProperty(document, 'visibilityState')));
        Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'hidden' });
        yield* Announcer.say({ text: 'Upload failed', urgent: true }).effect;
        yield* Effect.sleep('50 millis');
        assert.deepStrictEqual(element(), []);
        Reflect.deleteProperty(document, 'visibilityState');
        document.dispatchEvent(new Event('visibilitychange'));

        yield* Effect.promise(() => expect.poll(element).toStrictEqual(['Upload failed']));
    }),
);
