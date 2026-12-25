import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { FileDropTargetCases } from '#/drag/file-drop-target.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const carry = (...names: readonly (readonly [name: string, type: string])[]) => {
    const dataTransfer = new DataTransfer();
    names.forEach(([name, type]) => {
        dataTransfer.items.add(new File(['0'], name, { type }));
    });
    return (type: 'dragenter' | 'dragover' | 'dragleave' | 'drop', target: Element = page.getByTestId('intake').element()) =>
        Effect.sync(() => {
            const event = new DragEvent(type, { dataTransfer, bubbles: true, cancelable: true });
            target.dispatchEvent(event);
            return event.defaultPrevented;
        });
};

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps its mark while files cross its parts, and drops it when they leave',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(FileDropTargetCases.any);
        const drag = carry(['plan.pdf', 'application/pdf'], ['north.png', 'image/png']);
        const part = page.getByText('Drop drawings here').element();
        yield* drag('dragenter');
        yield* reads('Over', '2 files');
        yield* drag('dragenter', part);
        yield* drag('dragleave');
        yield* reads('Over', '2 files');
        yield* drag('dragleave', part);
        yield* reads('Over', '');
    }),
);

it.live(
    'takes the first file it may, and tells a file of another kind from one too many',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(FileDropTargetCases.pictures);
        const drag = carry(['notes.txt', 'text/plain'], ['Plan.DWG', ''], ['north.png', 'image/png']);
        yield* drag('dragenter');
        yield* reads('Over', '1 files');
        yield* drag('drop');
        yield* reads('Taken', 'Plan.DWG');
        yield* reads('Left out', 'notes.txt');
        yield* reads('Too many', 'north.png');
        yield* reads('Over', '');
    }),
);

it.live(
    'takes nothing while disabled, yet keeps the browser from opening the file',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(FileDropTargetCases.disabled);
        const drag = carry(['plan.pdf', 'application/pdf']);
        assert.isTrue(yield* drag('dragenter'));
        assert.isTrue(yield* drag('drop'));
        yield* reads('Over', '');
        yield* reads('Taken', '');
    }),
);
