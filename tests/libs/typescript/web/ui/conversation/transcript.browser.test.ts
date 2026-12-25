import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Number } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { TranscriptCases } from '#/conversation/transcript.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const viewport = () => page.getByRole('region', { name: 'Conversation' }).element();

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const waitForValue = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read, { timeout: 8000 }).toStrictEqual(value));

const waitUntil = (check: () => boolean) => Effect.promise(() => expect.poll(check, { timeout: 8000 }).toBe(true));

const appears = (text: string) => waitUntil(() => page.getByText(text, { exact: true }).query()?.checkVisibility({ opacityProperty: true, visibilityProperty: true }) === true);

const atEnd = () => Math.abs(viewport().scrollHeight - viewport().clientHeight - viewport().scrollTop) < 2;

const topOf = (text: string) => Number.round(page.getByText(text, { exact: true }).element().getBoundingClientRect().top - viewport().getBoundingClientRect().top, 0);

const readStatus = (name: string) => page.getByRole('status', { name }).element().textContent;

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'opens at its end, brings a question sent from above near the top, and follows the answer once it fills the room',
    Effect.fnUntraced(function* () {
        yield* openCase(TranscriptCases.long);
        yield* waitUntil(atEnd);
        viewport().scrollTop -= 900;
        yield* waitForValue(() => atEnd(), false);
        yield* press('Ask');
        yield* waitUntil(() => topOf('Newest question') > 0 && topOf('Newest question') < 120);
        yield* press('Arrive');
        yield* waitUntil(() => topOf('Newest question') < 120);
        yield* press('Arrive');
        yield* press('Arrive');
        yield* press('Arrive');
        yield* waitUntil(atEnd);

        expect(topOf('Newest question')).toBeLessThan(0);
    }, Effect.scoped),
);

it.live(
    'counts what came while the reader is above, keeps the place, and goes to the end by its button',
    Effect.fnUntraced(function* () {
        yield* openCase(TranscriptCases.long);
        yield* waitUntil(atEnd);
        viewport().scrollTop -= 1200;
        yield* waitForValue(() => atEnd(), false);
        yield* waitUntil(() => readStatus('Place') !== '');
        yield* appears('Question 26');
        const top = topOf('Question 26');
        yield* press('End');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: '1 new message' })).toBeVisible());
        assert.strictEqual(topOf('Question 26'), top);
        yield* press('1 new message');
        yield* waitUntil(atEnd);

        yield* Effect.promise(() => expect.element(page.getByRole('region', { name: 'Conversation' })).toHaveFocus());
    }, Effect.scoped),
);

it.live(
    'asks for older messages once as the first turn nears, and the turn on screen stays where it was',
    Effect.fnUntraced(function* () {
        yield* openCase(TranscriptCases.older);
        yield* waitUntil(atEnd);
        viewport().scrollTop = 40;
        yield* waitUntil(() => page.getByText('Question 10', { exact: true }).query() !== null);
        const top = topOf('Question 10');
        yield* waitUntil(() => viewport().scrollTop > 200);

        assert.approximately(topOf('Question 10'), top, 45);
        viewport().scrollTop -= 100;
        yield* waitUntil(() => page.getByText('Question 9', { exact: true }).query() !== null);
    }, Effect.scoped),
);

it.live(
    'opens where the reader stopped',
    Effect.fnUntraced(function* () {
        yield* openCase(TranscriptCases.resumed);

        yield* waitUntil(() => readStatus('Place').startsWith('8 30 '));
    }, Effect.scoped),
);

it.live(
    'keeps a step in place when it opens at the end',
    Effect.fnUntraced(function* () {
        yield* openCase(TranscriptCases.steps);
        const step = page.getByText('Tested web-ui', { exact: true });
        yield* appears('Tested web-ui');
        const top = topOf('Tested web-ui');
        yield* Effect.promise(() => userEvent.click(step));
        yield* waitUntil(() => viewport().scrollHeight > viewport().clientHeight + 400);
        yield* Effect.sleep('300 millis');

        assert.strictEqual(topOf('Tested web-ui'), top);
    }, Effect.scoped),
);

it.live(
    'tells how each step ended in the words of its tool, and keeps a mention a chip',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(TranscriptCases.steps);
        const readSteps = () => [...container.querySelectorAll<HTMLElement>('[data-status]')].map((step) => `${step.dataset['status']}: ${(step.querySelector('summary') ?? step).textContent}`);
        yield* waitForValue(readSteps, ['done: Tested web-ui', 'failed: web-motion has failures', 'stopped: Remove files stopped']);

        assert.deepStrictEqual(
            [...container.querySelectorAll('[part~=Transcript-mention]')].map(({ textContent }) => textContent),
            ['@Ada'],
        );

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }, Effect.scoped),
);

it.live(
    'gives focus to the outcome after an answer, so a second Enter grants nothing',
    Effect.fnUntraced(function* () {
        const { keyboard, container } = yield* openCase(TranscriptCases.asks);
        const first = page.getByRole('group', { name: 'Allow RunTests?' });
        yield* Effect.promise(() => userEvent.click(first.getByRole('checkbox')));
        first.getByRole('button', { name: 'Allow', exact: true }).element().focus();
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.element(first).toHaveFocus());
        yield* keyboard('{Enter}');
        yield* waitForValue(() => readStatus('Answer'), 'first true true ');

        const second = page.getByRole('group', { name: 'Allow Remove files?' });
        assert.lengthOf(second.getByRole('checkbox').elements(), 0);
        yield* Effect.promise(() => userEvent.fill(second.getByRole('textbox'), 'Still needed'));
        yield* Effect.promise(() => userEvent.click(second.getByRole('button', { name: 'Deny' })));
        yield* waitForValue(() => readStatus('Answer'), 'second false false Still needed');

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }, Effect.scoped),
);

it.live(
    'shows a thought, a tool and a sentence that still print, and says once that the answer is there',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(TranscriptCases.writing);
        yield* appears('Thought');
        yield* appears('Running RunTests');
        assert.strictEqual(container.querySelector('strong')?.textContent, 'works');
        const readAnnouncement = () => container.querySelector('[part~=Transcript-status]')?.textContent;
        assert.strictEqual(readAnnouncement(), 'Answering');
        yield* press('End');

        yield* waitForValue(readAnnouncement, 'Answer complete');
    }, Effect.scoped),
);

it.live(
    'names a thought under way and speaks Persian from right to left',
    Effect.fnUntraced(function* () {
        yield* Effect.scoped(
            Effect.gen(function* () {
                yield* openCase(TranscriptCases.arriving);
                yield* appears('Thinking');
            }),
        );
        yield* openCase(TranscriptCases.persian);
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'اجازه دادن' }).first()).toBeVisible());
        const allow = page.getByRole('button', { name: 'اجازه دادن' }).first().element();
        const deny = page.getByRole('button', { name: 'رد کردن' }).first().element();

        assert.isAbove(allow.getBoundingClientRect().left, deny.getBoundingClientRect().left);
    }, Effect.scoped),
);

it.live(
    'keeps the keyboard in place as a message is sent again and as the last version comes up',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(TranscriptCases.mixed);
        const focus = (name: string) =>
            Effect.promise(async () => {
                await expect.element(page.getByRole('button', { name })).toBeVisible();

                page.getByRole('button', { name }).element().focus();
            });

        yield* focus('Try again');
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.element(page.getByText('Sending', { exact: true })).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('article', { name: 'You' })).toHaveFocus());

        yield* focus('Next version');
        yield* keyboard('{Enter}{Enter}');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Next version' })).toHaveAttribute('aria-disabled', 'true'));
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Next version' })).toHaveFocus());
    }, Effect.scoped),
);

it.live(
    'asks for older messages again once the reader comes back from a load that brought none',
    Effect.fnUntraced(function* () {
        yield* openCase(TranscriptCases.unloaded);
        yield* waitUntil(atEnd);
        viewport().scrollTop = 0;
        yield* waitForValue(() => readStatus('Requests'), '1');
        viewport().scrollTop = 2000;
        yield* waitUntil(() => page.getByText('Question 10', { exact: true }).query() === null);
        viewport().scrollTop = 0;

        yield* waitForValue(() => readStatus('Requests'), '2');
    }, Effect.scoped),
);

it.live(
    'draws each message in the direction of its own text, its code in color, and a tool nobody declared by its name',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(TranscriptCases.mixed);
        yield* waitForValue(() => container.querySelector('[data-syntax=keyword]')?.textContent.trim(), 'const');

        assert.deepStrictEqual(
            ['[part~=Transcript-bubble]', '[part~=Transcript-text] p', '[part~=Transcript-text] pre'].map((selector) => getComputedStyle(container.querySelector(selector) ?? container).direction),
            ['ltr', 'rtl', 'ltr'],
        );
        assert.strictEqual(container.querySelector('figcaption')?.textContent, 'sum.ts');
        assert.strictEqual(container.querySelector('[part~=Transcript-toolCall]')?.textContent, 'constructor stopped');

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }, Effect.scoped),
);

it.live(
    'says what an agent waits for, one question after the other',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(TranscriptCases.asks);
        const status = () => container.querySelector('[part~=Transcript-status]')?.textContent;
        yield* waitForValue(status, 'Allow RunTests?');
        yield* Effect.promise(() => userEvent.click(page.getByRole('group', { name: 'Allow RunTests?' }).getByRole('button', { name: 'Allow', exact: true })));

        yield* waitForValue(status, 'Allow Remove files?');
    }, Effect.scoped),
);
