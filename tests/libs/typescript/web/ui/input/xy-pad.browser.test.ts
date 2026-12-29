import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { openControl } from '#/input/open-control.browser';
import { XyPadCases } from '#/input/xy-pad.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = openControl('.part-InputXyPad-control');

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([{ direction: 'ltr' }, { direction: 'rtl' }])(
    'puts the point where it was pressed, from the top left of a picture, in $direction',
    Effect.fnUntraced(function* ({ direction }) {
        const { container, pointer, expectStatus, at } = yield* open(XyPadCases.point);
        container.dir = direction;
        yield* pointer({ ...at(0.2, 0.7), keys: '[MouseLeft>]' });
        yield* expectStatus('Value', '20, 70');
        yield* pointer(at(0.8, 0.9), { keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', '80, 90');
    }),
);

it.live(
    'moves the point along both axes by the arrow keys of either',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* open(XyPadCases.point);
        page.getByRole('slider', { name: 'Across' }).element().focus();
        yield* keyboard('{ArrowRight}');
        yield* expectStatus('Saves', '55, 25');
        yield* keyboard('{ArrowDown}');
        yield* expectStatus('Saves', '55, 25 | 55, 30');
    }),
);

it.live.each([
    { grip: 'a corner', start: { x: 0.6, y: 0.6 }, end: { x: 0.8, y: 0.9 }, region: '20-80 by 20-90' },
    { grip: 'an edge', start: { x: 0.2, y: 0.4 }, end: { x: 0.1, y: 0.9 }, region: '10-60 by 20-60' },
    { grip: 'its middle', start: { x: 0.4, y: 0.4 }, end: { x: 0.6, y: 0.5 }, region: '40-80 by 30-70' },
    { grip: 'its middle, past the picture', start: { x: 0.4, y: 0.4 }, end: { x: 1.4, y: 0.4 }, region: '60-100 by 20-60' },
    { grip: 'a corner, through the other', start: { x: 0.2, y: 0.2 }, end: { x: 0.9, y: 0.9 }, region: '55-60 by 55-60' },
] as const)(
    'crops by $grip',
    Effect.fnUntraced(function* ({ start, end, region }) {
        const { pointer, expectStatus, at } = yield* open(XyPadCases.crop);
        yield* pointer({ ...at(start.x, start.y), keys: '[MouseLeft>]' }, at(end.x, end.y));
        yield* expectStatus('Value', region);
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', region);
    }),
);

it.live.each(['point', 'crop'] as const)(
    'names each axis of a %s for a screen reader',
    Effect.fnUntraced(function* (state) {
        const { container } = yield* open(XyPadCases[state]);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
