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
        const textsOf = (live: string) => [...container.querySelectorAll(`[aria-live='${live}'] > *`)].map((spoken) => spoken.textContent);
        yield* Effect.forEach(
            [
                { text: '1 result', delay: Duration.millis(20) },
                { text: '12 results', delay: Duration.millis(20) },
            ],
            (announcement) => Announcer.say(announcement).effect,
        );
        yield* Effect.promise(() => expect.poll(() => textsOf('polite')).toStrictEqual(['12 results']));
        yield* Effect.forEach([{ text: 'Saved' }, { text: 'Upload failed', urgent: true }, { text: 'Saved' }], (announcement) => Announcer.say(announcement).effect);

        yield* Effect.promise(() => expect.poll(() => textsOf('polite')).toStrictEqual(['12 results', 'Saved', 'Saved']));
        assert.deepStrictEqual(textsOf('assertive'), ['Upload failed']);
    }),
);
