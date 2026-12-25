import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { FileCases } from '#/input/file.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const makeFile = (name: string, type: string, size = 4) => new File([new Uint8Array(size)], name, { type, lastModified: 1 });

const paste = (name: string, files: readonly File[]) =>
    Effect.sync(() => {
        const clipboardData = new DataTransfer();
        files.forEach((item) => {
            clipboardData.items.add(item);
        });
        page.getByRole('button', { name, exact: true })
            .element()
            .dispatchEvent(Object.assign(new Event('paste', { bubbles: true, cancelable: true }), { clipboardData }));
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'adds files beside those of the server, once each, and says of every other why it was refused',
    Effect.fnUntraced(function* () {
        const { expectStatus, container } = yield* openCase(FileCases.several);
        yield* paste('Choose files', [makeFile('roof.png', 'image/png'), makeFile('notes.txt', 'text/plain'), makeFile('notes.txt', 'text/plain'), makeFile('site.pdf', 'application/pdf', 3_000_001)]);
        yield* expectStatus('Files', 'plan.pdf roof.png');
        yield* Effect.promise(() => expect.element(page.getByText('notes.txt: this kind of file is not accepted')).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByText('site.pdf: the file is too large')).toBeVisible());
        yield* paste('Choose files', [makeFile('roof.png', 'image/png'), makeFile('wall.png', 'image/png'), makeFile('door.png', 'image/png')]);
        yield* expectStatus('Files', 'plan.pdf roof.png wall.png');
        yield* Effect.promise(() => expect.element(page.getByText('door.png: there is no room for more files')).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('progressbar', { name: 'Upload of roof.png' })).toBeVisible());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.live(
    'tries a failed file again, and keeps focus in the field once a file is removed',
    Effect.fnUntraced(function* () {
        const { expectFocus, expectStatus } = yield* openCase(FileCases.several);
        yield* Effect.promise(() => expect.element(page.getByText('The connection dropped')).toBeVisible());
        yield* press('Try plan.pdf again');
        yield* expectStatus('Retried', 'server-1');
        yield* press('Remove plan.pdf');
        yield* expectStatus('Files', '');
        yield* expectFocus(page.getByRole('button', { name: 'Choose files' }));
    }),
);

it.live(
    'replaces the file where one alone fits',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(FileCases.one);
        yield* paste('Choose a file', [makeFile('roof.png', 'image/png')]);
        yield* expectStatus('Files', 'roof.png');
    }),
);
