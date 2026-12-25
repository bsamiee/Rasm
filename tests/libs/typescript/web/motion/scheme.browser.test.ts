import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Array, Effect, Number, Record } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const scheme = MotionScheme.of({ visualDuration: '200 millis', ratio: 3, bounce: 0.4 });

const read = (node: Element) => ({ ...Record.map(MotionToken.scale, (_, token) => MotionToken.timing(node, token).duration), hasTravel: MotionToken.hasTravel(node) });

const furthest = (node: Element, easing: string) => {
    const effect = new KeyframeEffect(node, [], { duration: 100, easing, fill: 'both' });
    const animation = new Animation(effect);
    return Array.max(
        Array.makeBy(101, (elapsed) => {
            animation.currentTime = elapsed;
            return effect.getComputedTiming().progress ?? 0;
        }),
        Number.Order,
    );
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'spaces both families by the ratio of the scheme, and lets movement alone overshoot',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: scheme.toCss() });
        const node = yield* attachElement('div');
        const timings = Record.map(MotionToken.scale, (_, token) => MotionToken.timing(node, token));

        (['spatial', 'effects'] as const).forEach((family) => {
            assert.approximately(timings[family].duration / timings[`${family}-fast`].duration, 3, 0.05);
            assert.approximately(timings[`${family}-slow`].duration / timings[family].duration, 3, 0.05);
        });
        assert.isAbove(furthest(node, timings.spatial.easing), 1);
        assert.strictEqual(furthest(node, timings.effects.easing), 1);
    }),
);

it.effect(
    'stops movement and keeps fades once the reader asks for reduced motion',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: scheme.toCss() });
        const node = yield* attachElement('div');
        const moving = read(node);
        yield* emulateMedia({ reducedMotion: 'reduce' });

        assert.isTrue(moving.hasTravel);
        assert.deepStrictEqual(read(node), { ...moving, 'spatial-fast': 0, spatial: 0, 'spatial-slow': 0, hasTravel: false });
    }),
);

it.effect(
    'applies the policy of the nearest region to the pairs a stylesheet names',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: `${scheme.toCss()} [data-probe] { transition: translate var(--motion-spatial), opacity var(--motion-effects); }` });
        const durations = ['', 'reduced', 'disabled'].map((policy) => {
            const region = document.createElement('div');
            region.innerHTML = '<div data-probe=""></div>';
            region.dataset['motion'] = policy;
            document.body.append(region);
            const [spatial = '', effects = ''] = getComputedStyle(region.children[0] ?? region).transitionDuration.split(', ');
            region.remove();
            return [spatial !== '0s', effects !== '0s'];
        });

        assert.deepStrictEqual(durations, [
            [true, true],
            [false, true],
            [false, false],
        ]);
    }),
);

it.effect(
    'gives a shadow tree a scheme of its own, read in the units its author wrote',
    Effect.fnUntraced(function* () {
        const host = yield* attachElement('div');
        const root = host.attachShadow({ mode: 'open' });
        const inside = document.createElement('div');
        const sheet = new CSSStyleSheet();
        const slow = MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('900 millis', [0.2, 0, 0, 1])) });
        sheet.replaceSync(`${slow.toCss({ selector: ':host', declarations: 'unregistered' })} div { --motion-effects-duration: 250ms; }`);
        root.adoptedStyleSheets = [sheet];
        root.append(inside);

        assert.deepStrictEqual(MotionToken.timing(inside, 'spatial'), { duration: 900, easing: 'cubic-bezier(0.2, 0, 0, 1)' });
        assert.strictEqual(MotionToken.timing(inside, 'effects').duration, 250);
        assert.strictEqual(MotionToken.timing(yield* attachElement('div'), 'spatial').duration, 0);
    }),
);

it.effect(
    'gives a script no time and no travel while its tab is hidden, where no animation advances',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: scheme.toCss() });
        const node = yield* attachElement('div');
        vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');

        assert.deepStrictEqual(read(node), { ...Record.map(MotionToken.scale, () => 0), hasTravel: false });
    }),
);
