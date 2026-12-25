import { assert, it } from '@effect/vitest';
import { Spectrum } from '@rasm/uxp/spectrum';
import { Effect, Function, Option, Queue, Stream } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

class Node extends EventTarget {
    readonly append = Function.constVoid;
    readonly setAttribute = Function.constVoid;
}

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'tells every listener of a picker what a person chose, and none what code selected',
    Effect.fnUntraced(function* () {
        vi.stubGlobal('document', { createElement: () => new Node() });
        const changes = yield* Queue.unbounded<string>();
        const picker = Spectrum.picker('Width', [
            ['Narrow', 1],
            ['Wide', 2],
        ]);
        const report = () => {
            picker.element.dispatchEvent(new Event('change'));
        };
        yield* Effect.forEach(['first', 'second'], (listener) => Stream.runForEach(picker.changes, () => Queue.offer(changes, `${listener} ${Option.getOrThrow(picker.read())}`)).pipe(Effect.forkScoped({ startImmediately: true })));
        picker.element.selectedIndex = 1;
        report();
        assert.sameMembers(yield* Queue.takeN(changes, 2), ['first 2', 'second 2']);
        picker.select(1);
        report();
        picker.element.selectedIndex = 1;
        report();
        assert.sameMembers(yield* Queue.takeN(changes, 2), ['first 2', 'second 2']);
        assert.strictEqual(yield* Queue.size(changes), 0);
    }),
);
