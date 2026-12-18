import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, it } from '@effect/vitest';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Effect, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [MODELS] --------------------------------------------------------------------------

const ShellSurface = Html.component({ name: 'ShellSurface', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => AppShell(h, { props: {}, slots: { header: h.h1('Project'), main: h.p('Drawing contents'), footer: h.p('Copyright') } }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'hydrates AppShell via Ssr.ssr',
    Effect.fnUntraced(
        function* () {
            const shellSsr = yield* Ssr.ssr(ShellSurface, {});
            assert.include(shellSsr.adopted, '/ShellSurface');
        },
        Effect.scoped,
        Effect.provide(TestHost.layer()),
    ),
);
