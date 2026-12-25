import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-render-intl-allocation', {
    valid: [
        { name: 'accepts a formatter held at module level', code: `import { Html } from 'effect/ui/html'; const fmt = new Intl.NumberFormat('en'); Html.component('a').make({ update: (m) => m, view: (h, m) => h.span(fmt.format(m)) });` },
        { name: 'accepts a Map cache keyed by a locale', code: `import { Html } from 'effect/ui/html'; const cache = new Map(); Html.component('a').make({ update: (m) => m, view: (h) => cache.getOrInsertComputed(h.props.locale, (tag) => new Intl.Segmenter(tag)) });` },
        { name: 'accepts a WeakMap cache keyed by held settings', code: `import { Html } from 'effect/ui/html'; const cache = new WeakMap(); Html.component('a').make({ view: (h) => cache.getOrInsertComputed(h.props.settings, ({ locale }) => new Intl.NumberFormat(locale)) });` },
        {
            name: 'accepts a builder memoized at module level',
            code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html'; const format = Function.memoize((opts: Intl.NumberFormatOptions) => new Intl.NumberFormat('en', opts)); Html.component('a').make({ update: (m) => m, view: (h) => format(h.props.opts) });`,
        },
        { name: 'accepts a formatter built in init', code: `import { Html } from 'effect/ui/html'; Html.component('a').make({ init: () => new Intl.NumberFormat('en'), update: (m) => m, view: (h) => h.div() });` },
        { name: 'accepts a formatter built in a deferred callback', code: `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => subscribe(() => new Intl.NumberFormat('en')) });` },
        { name: 'ignores Intl.Locale', code: `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.div(new Intl.Locale(h.props.locale).language) });` },
        { name: 'accepts a bound component over a module formatter', code: `import { Html } from 'effect/ui/html'; const fmt = new Intl.NumberFormat('en'); function render(h) { return h.span(fmt.format(1)); } const builder = Html.component('a'); builder.make({ view: render });` },
        { name: 'accepts a view replaced before make', code: `import { Html } from 'effect/ui/html'; const render = () => new Intl.NumberFormat('en'); const spec = { view: render }; spec.view = other; Html.component('a').make(spec);` },
    ],
    invalid: [
        {
            name: 'reports Function.memoize created per call inside a render helper',
            code: `import { Function } from 'effect';\nimport { Html } from 'effect/ui/html';\nconst render = (options) => {\nconst format = Function.memoize((key) => new Intl.NumberFormat('en', key));\nreturn format(options);\n};\nHtml.component('a').make({ view: (h) => render(h.props.options) });`,
            errors: [{ messageId: 'allocated', line: 4 }],
        },
        {
            name: 'reports a formatter built in each lifecycle callback',
            code: `import { Component } from 'effect/ui';\nimport { Html } from 'effect/ui/html';\nHtml.component('a').make({\nupdate: ($, m) => new Intl.PluralRules('en').select(m),\nview: (h, m) => h.span(new Intl.NumberFormat('en').format(m)),\nparts: (p) => ({ label: new Intl.ListFormat('en').format(p.props.items) }) });\nComponent.define('b').logic({\nupdate: ($) => new globalThis.Intl.DateTimeFormat('en').format($.model) });`,
            errors: [
                { messageId: 'allocated', line: 4 },
                { messageId: 'allocated', line: 5 },
                { messageId: 'allocated', line: 6 },
                { messageId: 'allocated', line: 8 },
            ],
        },
        { name: 'reports a formatter built in a part', code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ parts: (p) => ({ text: p.part((b) => b.title(new Intl.NumberFormat('en').format(1))) }) });`, errors: [{ messageId: 'allocated', line: 2 }] },
        {
            name: 'reports a formatter cached in a Map of one render',
            code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({\nview: (h) => {\nconst local = new Map();\nreturn local.getOrInsertComputed(h.props.locale, (tag) => new Intl.Segmenter(tag));\n} });`,
            errors: [{ messageId: 'allocated', line: 5 }],
        },
        {
            name: 'reports a builder memoized and called in one expression',
            code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => Function.memoize((opts) => new Intl.NumberFormat('en', opts))(h.props.opts) });`,
            errors: [{ messageId: 'allocated', line: 2 }],
        },
        {
            name: 'reports a builder memoized in view',
            code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => {\nconst format = Function.memoize((opts) => new Intl.NumberFormat('en', opts));\nreturn format(h.props.opts);\n} });`,
            errors: [{ messageId: 'allocated', line: 3 }],
        },
        {
            name: 'reports a cache keyed by a new object',
            code: `import { Html } from 'effect/ui/html';\nconst cache = new WeakMap();\nHtml.component('a').make({ view: (h) => cache.getOrInsertComputed({ locale: h.props.locale }, ({ locale }) => new Intl.NumberFormat(locale)) });`,
            errors: [{ messageId: 'allocated', line: 3 }],
        },
        {
            name: 'reports a cache keyed by a new locale',
            code: `import { Html } from 'effect/ui/html';\nconst cache = new WeakMap();\nHtml.component('a').make({ view: (h) => cache.getOrInsertComputed(new Intl.Locale(h.props.locale), (locale) => new Intl.NumberFormat(locale)) });`,
            errors: [{ messageId: 'allocated', line: 3 }],
        },
        {
            name: 'reports a memoized builder called with a new object',
            code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html';\nconst format = Function.memoize((options) => new Intl.NumberFormat('en', options));\nHtml.component('a').make({ view: () => format({ style: 'percent' }) });`,
            errors: [{ messageId: 'allocated', line: 2 }],
        },
        { name: 'reports a formatter called without new', code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => Intl.NumberFormat(h.props.locale).format(h.props.count) });`, errors: [{ messageId: 'allocated', line: 2 }] },
        {
            name: 'reports a formatter built in an Array.map callback',
            code: `import { Array } from 'effect'; import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => Array.map(h.props.values, (value) => new Intl.NumberFormat(h.props.locale).format(value)) });`,
            errors: [{ messageId: 'allocated', line: 2 }],
        },
        { name: 'reports a local helper called from a native map', code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: () => {\nconst format = (n) => new Intl.NumberFormat('en').format(n);\nreturn [0, 1].map((n) => format(n));\n} });`, errors: [{ messageId: 'allocated', line: 3 }] },
        {
            name: 'reports a formatter built for each value of a typed parameter',
            code: `import { Html } from 'effect/ui/html';\nconst render = (values: readonly number[]) => values.map((value) => new Intl.NumberFormat('de').format(value));\nHtml.component('amounts').make({ view: render });`,
            errors: [{ messageId: 'allocated', line: 2 }],
        },
        { name: 'reports a module helper view calls', code: `import { Html } from 'effect/ui/html';\nconst format = (n) => new Intl.NumberFormat('en').format(n);\nHtml.component('a').make({ view: () => format(1) });`, errors: [{ messageId: 'allocated', line: 2 }] },
        {
            name: 'reports a formatter class held at module level and built in a bound view',
            code: `import { Html } from 'effect/ui/html';\nconst Format = globalThis.Intl.NumberFormat;\nconst render = (h) => h.span(new Format().format(1));\nconst spec = { view: render };\nconst builder = Html.component('a'); builder.make(spec);`,
            errors: [{ messageId: 'allocated', line: 3 }],
        },
    ],
});

testRule('no-impure-ui-callback', {
    valid: [
        { name: 'accepts browser reads in an event handler', code: `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.button.on('click', () => ({ _tag: 'Measured', width: innerWidth, ratio: self.devicePixelRatio, at: Temporal.Now.instant() })) });` },
        { name: 'accepts names of browser globals the module binds', code: `import { Html } from 'effect/ui/html'; import { Image, name } from './parts'; Html.component('a').make({ view: (h, { event }) => h.div(name, event, new Image()) });` },
        { name: 'accepts a browser type in an annotation', code: `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.div(((node: HTMLElement | undefined) => String(node))(undefined)) });` },
        { name: 'accepts a managed runtime run in an event handler', code: `import { ManagedRuntime } from 'effect'; import { Html } from 'effect/ui/html'; const runtime = ManagedRuntime.make(layer); Html.component('a').make({ view: (h) => h.button.on('click', () => runtime.runFork(save)) });` },
        { name: 'accepts a timer in an event handler', code: `import { Html } from 'effect/ui/html'; Html.component('ok').make({ view: (h) => h.button.on('click', () => setTimeout(run, 50)) });` },
        { name: 'accepts a location read in an event handler', code: `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.button.on('click', () => ({ _tag: 'Opened', url: document.location.href })) });` },
        { name: 'accepts an Effect run in an event handler', code: `import { Effect } from 'effect'; import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.button.on('click', () => Effect.runSyncWith(ctx)(task)) });` },
        { name: 'accepts an Effect that update maps and returns', code: `import { Effect } from 'effect'; import { Html } from 'effect/ui/html'; Html.component('ok').make({ update: () => task.pipe(Effect.map(read)) });` },
        { name: 'accepts a runner that view inspects', code: `import { Effect } from 'effect'; import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.div(String(typeof Effect.runSync)) });` },
        { name: 'accepts a browser read at module level', code: `import { Html } from 'effect/ui'; Html.component('a').make({ update: (model) => model, view: (model) => h.div(model) }); document.title;` },
        { name: 'accepts a component in a generic factory', code: `import { Html } from 'effect/ui/html'; const Widget = { of: <A>(schema: A) => Html.component('a').make({ update: (m) => m, view: (h) => h.div() }) }; export { Widget };` },
        { name: 'accepts shortcuts held at module level', code: `import { Html, HtmlKeyboard } from 'effect/ui/html'; const KEYS = HtmlKeyboard.shortcuts([{ key: 'Escape', message: Msg.Close() }]); Html.component('a').make({ view: (h) => h.div.on('keydown', KEYS) });` },
        { name: 'accepts shortcuts that read the model', code: `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ view: (h, model) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: model.id }) }])) });` },
        {
            name: 'accepts shortcuts that read a value derived from the model',
            code: `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ parts: (p, model) => { const active = model.id; return { root: p.part((b) => b.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: active }) }]))) }; } });`,
        },
        { name: 'accepts a constant table of a class no option names', code: `import { Html } from 'effect/ui/html'; import { Shortcuts } from 'keys'; Html.component('a').make({ view: (h) => h.div.on('keydown', new Shortcuts({ close: 'Escape' })) });` },
        { name: 'accepts shortcuts that read this', code: `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ view: function (h) { return h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Escape', message: this.close() }])); } });` },
        { name: 'accepts a view a later spread can replace', code: `import { Html } from 'effect/ui/html'; const spec = { view: () => document.title, ...other }; Html.component('a').make(spec);` },
        { name: 'accepts a view replaced before make', code: `import { Html } from 'effect/ui/html'; const view = () => document.title; const spec = { view }; spec.view = other; Html.component('a').make(spec);` },
    ],
    invalid: [
        ...['innerWidth', 'devicePixelRatio', 'screen', 'indexedDB', 'scrollY', 'matchMedia'].flatMap((source) =>
            ['', 'globalThis.', 'self.', 'window.'].map((host) => ({ name: `reports ${host}${source} in view`, code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => h.div(String(${host}${source})) });`, errors: [{ messageId: 'global', line: 2 }] })),
        ),
        { name: 'reports a browser constructor in update', code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ update: () => ({ icon: new Image() }) });`, errors: [{ messageId: 'global', line: 2 }] },
        { name: 'reports the present time read through Temporal', code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => h.time(Temporal.Now.plainDateISO().toString()) });`, errors: [{ messageId: 'ambient', line: 2 }] },
        { name: 'reports a managed runtime run in update', code: `import { ManagedRuntime } from 'effect';\nimport { Html } from 'effect/ui/html';\nconst runtime = ManagedRuntime.make(layer);\nHtml.component('a').make({ update: () => runtime.runSync(load) });`, errors: [{ messageId: 'run', line: 4 }] },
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
            name: 'reports non-generic runtime factories constructing components',
            code: `import { Component } from 'effect/ui';\nimport { Html } from 'effect/ui/html';\nconst makeWidget = (sink: unknown) => Html.component('a').make({ view: () => sink });\nfunction makePanel() { return Component.define('b').make({ view: () => null }); }`,
            errors: [
                { messageId: 'factory', line: 3 },
                { messageId: 'factory', line: 4 },
            ],
        },
        {
            name: 'reports a constant table of a class the options name',
            code: `import { Html } from 'effect/ui/html';\nimport { Shortcuts } from 'keys';\nHtml.component('a').make({ view: (h) => h.div.on('keydown', new Shortcuts({ close: 'Escape' })) });`,
            options: [{ tables: { keys: ['Shortcuts'] } }],
            errors: [{ messageId: 'table', line: 3 }],
        },
        {
            name: 'reports constant HtmlKeyboard.shortcuts constructed inside view or parts even when strings or comments mention this',
            code: `import { Html, HtmlKeyboard } from 'effect/ui/html';\nHtml.component('a').make({\nview: (h) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ /* this */ key: 'Escape', message: Msg.Note({ text: 'this' }) }])),\nparts: (p) => ({ root: p.part((b) => b.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Submit() }]))) }) });`,
            errors: [
                { messageId: 'table', line: 3 },
                { messageId: 'table', line: 4 },
            ],
        },
        {
            name: 'reports a run, a browser read, and a definition in lifecycle callbacks',
            code: `import { Effect } from 'effect';\nimport { Html, Mount } from 'effect/ui';\nHtml.component('a').make({\nupdate: () => Effect.runSync(run),\nview: () => document.title,\nhead: () => Mount.make(f),\nparts: () => window.innerWidth });`,
            errors: [
                { messageId: 'run', line: 4 },
                { messageId: 'global', line: 5 },
                { messageId: 'definition', line: 6 },
                { messageId: 'global', line: 7 },
            ],
        },
        {
            name: 'reports helpers and update handlers of a bound component',
            code: `import { Html } from 'effect/ui/html';\nfunction read() { return globalThis.document.title; }\nconst spec = { view: () => read(), update: { Press: () => Date.now() } };\nconst builder = Html.component('a'); builder.make(spec);`,
            errors: [
                { messageId: 'global', line: 2 },
                { messageId: 'ambient', line: 3 },
            ],
        },
        { name: 'reports a browser read in a part', code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ parts: (p) => ({ header: p.part((b) => b.title(document.title)) }) });`, errors: [{ messageId: 'global', line: 2 }] },
        { name: 'reports a held runner called in an update handler', code: `import { Effect } from 'effect'; import { Html } from 'effect/ui/html';\nconst run = Effect.runSyncWith(ctx);\nHtml.component('a').make({ update: { Save: () => run(task) } });`, errors: [{ messageId: 'run', line: 3 }] },
        { name: 'reports a runner passed to pipe in update', code: `import { Effect, pipe } from 'effect';\nimport { Html } from 'effect/ui/html';\nHtml.component('a').make({ update: () => pipe(task, Effect.runSync) });`, errors: [{ messageId: 'run', line: 3 }] },
    ],
});
