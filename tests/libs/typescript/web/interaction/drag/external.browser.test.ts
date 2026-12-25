import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { ExternalDropCases } from '#/drag/external.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const carry =
    (dataTransfer: DataTransfer) =>
    (type: 'dragenter' | 'dragover' | 'dragleave' | 'drop', target: Element = page.getByTestId('intake').element()) =>
        Effect.sync(() => {
            const event = new DragEvent(type, { dataTransfer, bubbles: true, cancelable: true });
            target.dispatchEvent(event);
            return event.defaultPrevented;
        });

const files = (...names: readonly (readonly [name: string, type: string])[]) => {
    const dataTransfer = new DataTransfer();
    names.forEach(([name, type]) => {
        dataTransfer.items.add(new File(['0'], name, { type }));
    });
    return carry(dataTransfer);
};

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps its mark while files cross its parts, one of them replaced under the hand, and drops it when they leave',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ExternalDropCases.any);
        const drag = files(['plan.pdf', 'application/pdf'], ['north.png', 'image/png']);
        const label = page.getByText('Drop drawings here').element();
        yield* drag('dragenter');
        yield* drag('dragenter', label);
        yield* drag('dragleave');
        yield* expectStatus('Over', '2 files');
        const part = page.getByText('Let go of 2 files').element();
        assert.isFalse(label.isConnected);
        yield* drag('dragenter', part);
        yield* expectStatus('Over', '2 files');
        yield* drag('dragleave', part);
        yield* expectStatus('Over', '');
    }),
);

it.live(
    'takes the first file it may, and tells a file of another kind from one too many',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ExternalDropCases.pictures);
        const drag = files(['notes.txt', 'text/plain'], ['Plan.DWG', ''], ['north.png', 'image/png']);
        yield* drag('dragenter');
        yield* expectStatus('Over', '1 files');
        yield* drag('drop');
        yield* expectStatus('Taken', 'Plan.DWG');
        yield* expectStatus('Left out', 'notes.txt');
        yield* expectStatus('Too many', 'north.png');
        yield* expectStatus('Over', '');
    }),
);

it.live(
    'takes a link, and leaves words to the page',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ExternalDropCases.links);
        const link = new DataTransfer();
        const words = new DataTransfer();
        link.setData('text/uri-list', 'https://example.com/plan');
        words.setData('text/plain', 'Plan');

        assert.isFalse(yield* carry(words)('dragenter'));
        assert.isTrue(yield* carry(link)('dragenter'));

        yield* carry(link)('drop');
        yield* expectStatus('Taken', 'https://example.com/plan');
    }),
);

it.live(
    'takes nothing while disabled, yet keeps the browser from opening the file, there and beside it',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ExternalDropCases.disabled);
        const drag = files(['plan.pdf', 'application/pdf']);

        assert.isTrue(yield* drag('dragenter'));
        assert.isTrue(yield* drag('drop'));
        assert.isTrue(yield* drag('dragover', document.body));
        assert.isTrue(yield* drag('drop', document.body));

        yield* expectStatus('Over', '');
        yield* expectStatus('Taken', '');
    }),
);
