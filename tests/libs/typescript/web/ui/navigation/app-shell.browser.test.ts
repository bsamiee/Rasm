import { assert, it } from '@effect/vitest';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Effect, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [MODELS] --------------------------------------------------------------------------

const Shell = Html.component({ name: 'Shell', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => AppShell(h, { props: {}, slots: { header: h.h1('Project'), main: h.p('Drawing contents'), footer: h.p('Copyright') } }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'hydrates server-rendered markup without replacing it',
    Effect.fnUntraced(function* () {
        const { adopted } = yield* Ssr.ssr(Shell, {});
        assert.include(adopted, '/Shell');
    }, Effect.provide(TestHost.layer())),
);
