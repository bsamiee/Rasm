import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { FilePromise } from '@rasm/web-interaction/drag/file-promise';
import { Effect, Schema } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { FilePromiseCases } from '#/drag/file-promise.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'carries the file by its whole address into another application, under the name it is offered by',
    Effect.fnUntraced(function* () {
        yield* openCase(FilePromiseCases.plan);
        const link = page.getByRole('link', { name: 'Plan 1.2.pdf' });
        const carried = Effect.callback<readonly (string | undefined)[]>((resume) => {
            document.addEventListener('dragstart', ({ dataTransfer }) => resume(Effect.succeed(['DownloadURL', 'text/uri-list', 'text/plain'].map((type) => dataTransfer?.getData(type)))), { once: true });
        });
        const [data] = yield* Effect.all([carried, Effect.promise(() => userEvent.dragAndDrop(link, document.body))], { concurrency: 'unbounded' });
        const address = 'https://drawings.example/projects/files/plan.pdf?v=2';
        assert.deepStrictEqual(data, [`application/pdf:Plan 1.2.pdf:${address}`, address, address]);
    }),
);

it.each([
    { names: ['plan.pdf', '.plan', 'a..b', 'Grundriß – 2.pdf'], offered: true },
    { names: ['', '.', '..', 'a/b.pdf', '/plan.pdf', 'a:b.pdf', 'a\0.pdf'], offered: false },
])('offers $names as one file: $offered', ({ names, offered }) => {
    const accepts = Schema.is(FilePromise.fields.name);
    assert.deepStrictEqual(
        names.filter((name) => accepts(name) !== offered),
        [],
    );
});
