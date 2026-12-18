import { it } from '@effect/vitest';
import { SkipLink } from '@rasm/web-ui/navigation/skip-link';
import { Effect } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'encodes special fragment characters in the skip link target',
    Effect.fnUntraced(function* () {
        const skip = yield* HtmlPlay.make(SkipLink, { target: 'floor A#2' });
        yield* skip.expect(HtmlLocator.role('link')).toHaveAttribute('href', '#floor%20A%232');
    }, Effect.provide(TestHost.layer())),
);
