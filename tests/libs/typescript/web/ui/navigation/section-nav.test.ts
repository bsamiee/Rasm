import { assert, it } from '@effect/vitest';
import { SectionNav } from '@rasm/web-ui/navigation/section-nav';
import { Effect, Option } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'tracks rested section changes, encodes fragments and maintains exactly one current location',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(SectionNav, {
            sections: [
                { id: 'start', label: 'Overview' },
                { id: 'floor A#2', label: 'Plan' },
                { id: 'site', label: 'Site', href: '/?project=7#site' },
            ],
        });
        const plan = HtmlLocator.role('link', { name: 'Plan' });
        yield* play.expect(plan).toHaveAttribute('href', '#floor%20A%232');
        yield* play.expect(HtmlLocator.role('link', { name: 'Site' })).toHaveAttribute('href', '/?project=7#site');
        play.root.send({ _tag: 'Placed', id: Option.some('start') });
        yield* play.expect(HtmlLocator.role('link', { name: 'Overview' })).toHaveAttribute('aria-current', 'location');
        assert.deepStrictEqual(play.root.emitted, []);
        yield* play.click(plan);
        play.root.send({ _tag: 'Rested', id: Option.some('floor A#2') });
        yield* play.expect(plan).toHaveAttribute('aria-current', 'location');
        yield* play.expect(Locator.attr('aria-current', 'location')).toHaveCount(1);
        play.root.send({ _tag: 'Rested', id: Option.some('floor A#2') });
        yield* TestHost.settle;
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Navigated', id: Option.some('floor A#2') }]);
    }, Effect.provide(TestHost.layer())),
);
