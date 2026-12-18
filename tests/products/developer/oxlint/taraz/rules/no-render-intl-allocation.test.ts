import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-render-intl-allocation', {
    valid: [
        {
            name: 'allows reusing module-level formatters, Map/WeakMap caches by stable key, and memoized builders',
            code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html'; const fmt = new Intl.NumberFormat('en'); const mapCache = new Map(); const weakCache = new WeakMap(); const format = Function.memoize((opts: Intl.NumberFormatOptions) => new Intl.NumberFormat('en', opts)); Html.component('a').make({ update: (m) => m, view: (h, m) => h.span(fmt.format(m), mapCache.getOrInsertComputed(h.props.locale, (tag) => new Intl.Segmenter(tag)), weakCache.getOrInsertComputed(h.props.settings, ({ locale }) => new Intl.NumberFormat(locale)), format(h.props.opts)) });`,
        },
        {
            name: 'allows Intl construction in init, deferred callbacks, Intl.Locale, and mutated spec objects',
            code: `import { Html } from 'effect/ui/html'; Html.component('a').make({ init: () => new Intl.NumberFormat('en'), update: (m) => m, view: (h) => subscribe(() => new Intl.NumberFormat('en')) }); Html.component('b').make({ view: (h) => h.div(new Intl.Locale(h.props.locale).language) }); const render = () => new Intl.NumberFormat('en'); const spec = { view: render }; spec.view = other; Html.component('c').make(spec);`,
        },
    ],
    invalid: [
        {
            name: 'reports direct Intl formatter allocations across update, view, parts, and Component.define logic',
            code: `import { Component } from 'effect/ui';\nimport { Html } from 'effect/ui/html';\nHtml.component('a').make({\nupdate: ($, m) => new Intl.PluralRules('en').select(m),\nview: (h, m) => h.span(new Intl.NumberFormat('en').format(m)),\nparts: (p) => ({ label: new Intl.ListFormat('en').format(p.props.items), text: p.part((b) => b.title(new Intl.NumberFormat('en').format(1))) }) });\nComponent.define('b').logic({\nupdate: ($) => new globalThis.Intl.DateTimeFormat('en').format($.model) });`,
            errors: [
                { messageId: 'allocated', line: 4 },
                { messageId: 'allocated', line: 5 },
                { messageId: 'allocated', line: 6 },
                { messageId: 'allocated', line: 6 },
                { messageId: 'allocated', line: 8 },
            ],
        },
        {
            name: 'reports non-reused local Map, inline Function.memoize, and WeakMap or memoize called with fresh keys',
            code: `import { Function } from 'effect';\nimport { Html } from 'effect/ui/html';\nconst weak = new WeakMap();\nconst memo = Function.memoize((options) => new Intl.NumberFormat('en', options));\nHtml.component('a').make({\nview: (h) => {\nconst local = new Map();\nreturn [local.getOrInsertComputed(h.props.locale, (tag) => new Intl.Segmenter(tag)), Function.memoize((opts) => new Intl.NumberFormat('en', opts))(h.props.opts), weak.getOrInsertComputed({ locale: h.props.locale }, ({ locale }) => new Intl.NumberFormat(locale)), weak.getOrInsertComputed(new Intl.Locale(h.props.locale), (locale) => new Intl.NumberFormat(locale)), memo({ style: 'percent' })];\n} });`,
            errors: [
                { messageId: 'allocated', line: 4 },
                { messageId: 'allocated', line: 8 },
                { messageId: 'allocated', line: 8 },
                { messageId: 'allocated', line: 8 },
                { messageId: 'allocated', line: 8 },
            ],
        },
        {
            name: 'reports callable Intl.NumberFormat without new, Effect Array.map callbacks, and helper functions called during render',
            code: `import { Array } from 'effect';\nimport { Html } from 'effect/ui/html';\nconst format = (n) => new Intl.NumberFormat('en').format(n);\nconst Format = globalThis.Intl.NumberFormat;\nconst draw = (h) => h.span(new Format().format(1));\nconst spec = { view: draw };\nHtml.component('a').make({ view: (h) => [Intl.NumberFormat(h.props.locale).format(h.props.count), Array.map(h.props.values, (v) => new Intl.NumberFormat(h.props.locale).format(v)), format(1)] });\nconst builder = Html.component('b'); builder.make(spec);`,
            errors: [
                { messageId: 'allocated', line: 3 },
                { messageId: 'allocated', line: 5 },
                { messageId: 'allocated', line: 7 },
                { messageId: 'allocated', line: 7 },
            ],
        },
        {
            name: 'reports Function.memoize created per call inside a render helper',
            code: `import { Function } from 'effect';\nimport { Html } from 'effect/ui/html';\nconst render = (options) => {\nconst format = Function.memoize((key) => new Intl.NumberFormat('en', key));\nreturn format(options);\n};\nHtml.component('a').make({ view: (h) => render(h.props.options) });`,
            errors: [{ messageId: 'allocated', line: 4 }],
        },
    ],
});
