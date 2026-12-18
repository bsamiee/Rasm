import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('pure-ui-callback', {
    valid: [
        {
            name: 'allows side effects inside DOM event handlers, pure Effect combinators, and typeof inspection',
            code: `import { Effect } from 'effect'; import { Html } from 'effect/ui/html'; Html.component('ok').make({ view: (h) => [h.button.on('click', () => setTimeout(run, 50)), h.button.on('click', () => ({ _tag: 'Opened', url: document.location.href })), h.button.on('click', () => Effect.runSyncWith(ctx)(task)), h.div(String(typeof Effect.runSync))], update: () => task.pipe(Effect.map(read)) }); document.title;`,
        },
        {
            name: 'allows generic component factories and module-level or model-dependent HtmlKeyboard.shortcuts',
            code: `import { Html, HtmlKeyboard } from 'effect/ui/html'; const KEYS = HtmlKeyboard.shortcuts([{ key: 'Escape', message: Msg.Close() }]); const Widget = { of: <A>(schema: A) => Html.component('a').make({ update: (m) => m, view: (h) => h.div.on('keydown', KEYS) }) }; Html.component('b').make({ view: (h, model) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: model.id }) }])), parts: (p, model) => { const active = model.id; return { root: p.part((b) => b.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: active }) }]))) }; } }); Html.component('c').make({ view: function (h) { return h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Escape', message: this.close() }])); } }); export { Widget };`,
        },
        {
            name: 'allows spec objects extended by spread or mutated before make()',
            code: `import { Html } from 'effect/ui/html'; const spec = { view: () => document.title, ...other }; Html.component('a').make(spec); const view = () => document.title; const mutable = { view }; mutable.view = other; Html.component('b').make(mutable);`,
        },
    ],
    invalid: [
        {
            name: 'reports ambient WebSocket, timers, listeners, Date.now, and Math.random inside lifecycle callbacks',
            code: `import { Html } from 'effect/ui/html';\nconst draw = () => Array.from([1], () => Math.random());\nconst stamp = (rows: readonly string[]) => rows.map(() => Date.now());\nHtml.component('clock').make({\nview: () => [new WebSocket(url), draw(), stamp(['a'])],\ninit: () => globalThis.setTimeout(start, 1),\nonPropsChange: () => addEventListener('resize', resize) });`,
            errors: [
                { messageId: 'ambient', line: 2 },
                { messageId: 'ambient', line: 3 },
                { messageId: 'ambient', line: 5 },
                { messageId: 'ambient', line: 6 },
                { messageId: 'ambient', line: 7 },
            ],
        },
        {
            name: 'reports browser globals, Mount definitions, and Effect runs across lifecycle callbacks and helpers',
            code: `import { Effect as Fx, pipe } from 'effect';\nimport { Html, Mount } from 'effect/ui';\nfunction read() { return globalThis.document.title; }\nconst run = Fx.runSyncWith(ctx);\nHtml.component('a').make({\nupdate: { Save: () => [pipe(task, Fx.runSync), run(task)] },\nview: () => [document.title, read()],\nhead: () => Mount.make(f),\nparts: (p) => ({ size: window.innerWidth, header: p.part((b) => b.title(document.title)) }) });`,
            errors: [
                { messageId: 'global', line: 3 },
                { messageId: 'run', line: 6 },
                { messageId: 'run', line: 6 },
                { messageId: 'global', line: 7 },
                { messageId: 'definition', line: 8 },
                { messageId: 'global', line: 9 },
                { messageId: 'global', line: 9 },
            ],
        },
        {
            name: 'reports non-generic runtime factories constructing components',
            code: `import { Component } from 'effect/ui';\nimport { Html } from 'effect/ui/html';\nconst makeWidget = (sink: unknown) => Html.component('a').make({ view: () => sink });\nfunction makePanel() { return Component.define('b').make({ view: () => null }); }`,
            errors: [
                { messageId: 'factory', line: 3 },
                { messageId: 'factory', line: 4 },
            ],
        },
        {
            name: 'reports constant HtmlKeyboard.shortcuts constructed inside view or parts even when strings or comments mention this',
            code: `import { Html, HtmlKeyboard } from 'effect/ui/html';\nHtml.component('a').make({\nview: (h) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ /* this */ key: 'Escape', message: Msg.Note({ text: 'this' }) }])),\nparts: (p) => ({ root: p.part((b) => b.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Submit() }]))) }) });`,
            errors: [
                { messageId: 'shortcuts', line: 3 },
                { messageId: 'shortcuts', line: 4 },
            ],
        },
    ],
});
