import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { CarouselCases } from '#/collections/carousel.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof CarouselCases)[keyof typeof CarouselCases]) {
    const { container, expectStatus } = yield* openCase(state);
    const viewport = yield* Effect.fromNullishOr(container.querySelector<HTMLElement>("[part~='slides']"));
    const edge = viewport.matches(':dir(rtl)') ? 'right' : 'left';
    const showsSlides = (...names: readonly string[]) =>
        Effect.promise(() =>
            expect
                .poll(() => {
                    const visibleSlides = [...viewport.querySelectorAll("[part~='slide']:not([inert])")];
                    return { names: visibleSlides.map((slide) => slide.textContent), isAligned: Math.abs((visibleSlides[0]?.getBoundingClientRect()[edge] ?? Infinity) - viewport.getBoundingClientRect()[edge]) < 1 };
                })
                .toStrictEqual({ names, isAligned: true }),
        );
    const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));
    return { container, viewport, expectStatus, showsSlides, press };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: CarouselCases.english, back: -300, previous: 'Previous slide' },
    { state: CarouselCases.persian, back: 300, previous: 'اسلاید قبلی' },
])('opens at the last of three slides, scrolls to the one $previous asks for, and reports the one a person scrolls to', ({ state, back, previous }) =>
    Effect.gen(function* () {
        const { viewport, expectStatus, showsSlides, press } = yield* open(state);
        yield* showsSlides('Detail');
        yield* expectStatus('Reports', '');
        yield* press(previous);
        yield* showsSlides('Section');
        yield* expectStatus('Reports', 'Section');
        viewport.scrollBy({ left: back, behavior: 'instant' });
        yield* showsSlides('Plan');
        yield* expectStatus('Reports', 'Section Plan');
    }),
);

it.live(
    'turns back and forth by the arrow keys, and round the ends by its buttons, with nobody holding the slide',
    Effect.fnUntraced(function* () {
        const { viewport, showsSlides, press } = yield* open(CarouselCases.uncontrolled);
        yield* showsSlides('Plan');
        viewport.focus();
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* showsSlides('Section');
        yield* Effect.promise(() => userEvent.keyboard('{ArrowLeft}'));
        yield* showsSlides('Plan');
        yield* press('Previous slide');
        yield* showsSlides('Detail');
        yield* press('Next slide');
        yield* showsSlides('Plan');
    }),
);

it.live(
    'turns by an arrow key pressed the moment it opens',
    Effect.fnUntraced(function* () {
        const { viewport, showsSlides } = yield* open(CarouselCases.pages);
        viewport.focus();
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* showsSlides('Two', 'Three');
    }),
);

it.live(
    'keeps the slide a person was at when the slides change their order',
    Effect.fnUntraced(function* () {
        const { showsSlides, press } = yield* open(CarouselCases.english);
        yield* showsSlides('Detail');
        yield* press('Reverse the order');
        yield* showsSlides('Detail');
        yield* press('Next slide');
        yield* showsSlides('Section');
    }),
);

it.live(
    'turns two slides at a time, ends with the last two, and marks the page by its dot',
    Effect.fnUntraced(function* () {
        const { container, showsSlides, press } = yield* open(CarouselCases.pages);
        const isCurrentDot = (name: string) => Effect.promise(() => expect.element(page.getByRole('button', { name, exact: true })).toHaveAttribute('aria-current', 'true'));
        yield* showsSlides('One', 'Two');
        yield* press('Next slide');
        yield* showsSlides('Three', 'Four');
        yield* isCurrentDot('2 of 3');
        yield* press('3 of 3');
        yield* showsSlides('Four', 'Five');
        yield* isCurrentDot('3 of 3');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Next slide' })).toHaveAttribute('aria-disabled', 'true'));
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.live(
    'reaches the slide it was sent to while the page scrolls under it, and reports none it passes',
    Effect.fnUntraced(function* () {
        const { viewport, expectStatus, showsSlides, press } = yield* open(CarouselCases.tenSlides);
        yield* showsSlides('One');
        yield* press('Show the last');
        yield* Effect.promise(() => expect.poll(() => Math.abs(viewport.scrollLeft)).toBeGreaterThan(0));
        viewport.parentElement?.scrollIntoView({ block: 'center' });
        viewport.scrollTo({ left: viewport.scrollLeft, behavior: 'instant' });
        yield* showsSlides('Ten');
        yield* expectStatus('Reports', '');
    }),
);
