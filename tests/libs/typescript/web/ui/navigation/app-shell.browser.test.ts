import { assert, it } from '@effect/vitest';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Effect, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Shell = Html.component({ name: 'Shell', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => AppShell(h, { props: {}, slots: { header: h.h1('Project'), main: h.p('Drawing contents'), footer: h.p('Copyright') } }) });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'adopts the shell and preserves the skip target after hydration',
    Effect.fnUntraced(function* () {
        const { adopted, container, document } = yield* Ssr.ssr(Shell, {});
        const skip = container.querySelector('a');
        const main = container.querySelector('main');
        assert.include(adopted, '/Shell');
        assert.deepStrictEqual([skip?.textContent, main?.textContent, main?.tabIndex], ['Skip to content', 'Drawing contents', -1]);
        assert.strictEqual(document.getElementById(skip?.hash.slice(1) ?? ''), main);
    }, Effect.provide(TestHost.layer())),
);
