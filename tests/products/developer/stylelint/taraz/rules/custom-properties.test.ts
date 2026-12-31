import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import stylelint from 'stylelint';
import plugin from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';
import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-raw-token-literals', {
    setting: [true, { types: ['string'] }],
    accept: { 'var() reference without a string fallback': '@layer components { .label { --title: var(--title-token); } }' },
    reject: { 'quoted string fallback inside var()': { code: '@layer components { .label { --title: var(--title-token, «"Unavailable"»); } }', messages: /""Unavailable"" in custom property "--title"/v } },
});

testRule('no-raw-token-literals', {
    setting: [true, { ignoreColorSyntaxes: [] }],
    accept: {
        'oklch inside sub-layer @layer tokens.color': '@layer tokens.color { :root { --accent: oklch(67.75% 0.1815 288.2deg); } }',
        'relative color deriving from var()': '@layer components { .card { --tint: oklch(from var(--accent) l c h / 0.5); } }',
        'color-mix over token and transparent': '@layer components { .card { --tint: color-mix(in oklab, var(--accent) 50%, transparent); } }',
        'light-dark over tokens': '@layer components { .card { --fg: light-dark(var(--ink-l), var(--ink-d)); } }',
        'non-color hash identifier': '@layer components { .card { --anchor: #section-1; } }',
        'system color and keyword easing': '@layer components { .card { --fg: CanvasText; --ease: ease-out; } }',
        '@property initial-value registration': '@property --accent { syntax: "<color>"; inherits: false; initial-value: oklch(50% 0.1 200deg); }',
    },
    reject: {
        'raw oklch outside @layer tokens': { code: '@layer components { .card { --accent: «oklch(67.75% 0.1815 288.2deg)»; } }', messages: /"oklch\(67\.75% 0\.1815 288\.2deg\)" in custom property "--accent"/v },
        'nested @layer tokens inside a non-token layer': { code: '@layer components { @layer tokens { .card { --accent: «oklch(50% 0.1 200deg)»; } } }' },
        'raw cubic-bezier outside @layer tokens': { code: '@layer components { .card { --ease: «cubic-bezier(0.2, 0, 0, 1)»; } }' },
        'raw hex inside color-mix()': { code: '@layer components { .card { --tint: color-mix(in oklab, «#ffffff» 50%, transparent); } }' },
        'raw origin color inside relative color': { code: '@layer components { .card { --tint: oklch(from «#ffffff» l c h / 0.5); } }' },
        'raw color inside var() fallback': { code: '@layer components { .card { --tint: var(--accent, «oklch(50% 0.1 200deg)»); } }' },
        'raw color inside if() branch': { code: '@layer components { .card { --tint: if(style(--dark: 1): «oklch(20% 0.02 260deg)»; else: var(--surface)); } }' },
        'raw color inside typed attr() fallback': { code: '.card{--tint:attr(data-tint type(<color>),«oklch(50% 0.1 200deg)»);}' },
    },
});

testRule('no-raw-token-literals', {
    setting: [true, { allowRelativeColors: false }],
    accept: { 'custom function with an argument starting with from': '.card{--v:--custom(from var(--v));}' },
    reject: { 'relative color over var() when allowRelativeColors is false': { code: '@layer components { .card { --tint: «oklch(from var(--accent) l c h / 0.5)»; } }' } },
});

testRule('no-raw-token-literals', {
    setting: [true, { ignoreColorSyntaxes: ['hex', 'named'] }],
    accept: { 'hex delegated to color-no-hex': '@layer components { .card { --tint: #ffffff; } }', 'named color delegated to color-named': '@layer components { .card { --tint: rebeccapurple; } }', 'environment name matching a color keyword': '.card { --tint: env(red, var(--accent)); }' },
});

testRule('no-raw-token-literals', { reject: { 'hex and named colors when native color rules are off': { code: '.card{--fg:«#abc»;--bg:«red»;}', messages: [/"#abc" in custom property "--fg"/v, /"red" in custom property "--bg"/v] } } });

testRule('no-raw-token-literals', { rules: { 'color-no-hex': true, 'color-named': 'never' }, reject: { 'escaped named color missed by native color-named': { code: String.raw`.card{--fg:«r\65 d»;--bg:#abc;}` } } });

testRule('no-raw-token-literals', {
    setting: [true, { tokenLayers: [], tokenUnits: { px: [/^--frame-/v, 'box-shadow', 'border-radius', 'translate'], ms: ['--fade', 'transition'], s: 'animation-duration', '%': 'color-mix()' } }],
    accept: {
        'a registration and a zero duration for reduced motion': '@property --fade { syntax: "<time>"; initial-value: 1ms; inherits: false; } .a { --fade: 0ms; animation-duration: 0s; }',
        'an outline rendered with paired spread shadows': '.a { box-shadow: 0 0 0 1px var(--canvas), inset 0 0 0 1px var(--canvas); }',
        'unrelated dimensions and percentages': '.a { --line: 1px solid currentcolor; inline-size: 700px; border-radius: 50%; background: linear-gradient(transparent 42%, currentcolor); }',
        'query thresholds and token math': '.a { --frame-width: if(media(width > 700px): var(--wide); else: var(--small)); translate: calc(var(--offset) * 2); }',
        'a mix with a token weight and a complete endpoint': '.a { background: color-mix(in oklab, var(--scrim) var(--strength), transparent 100%); }',
        'custom property names preserve case': '.a { --Frame-width: 6px; }',
    },
    reject: {
        'a theme supplied elsewhere owns values even in the local token layer': { code: '@layer tokens { :root { --frame-gutter: «16px»; --frame-width: min(«700px», 100% - var(--frame-gutter)); --frame-radius: «22px»; --fade: «150ms» ease; --edge: «oklch(50% 0.1 200deg)»; } }' },
        'a shadow over a token color beside a ring': { code: '.a { box-shadow: 0 0 0 1px var(--ink), 0 «22px» «56px» «-10px» var(--ink); }' },
        'a mix weight in a ring color': { code: '.a { box-shadow: 0 0 0 1px color-mix(in oklab, var(--ink) «20%», transparent); }' },
        'a weight inside color math': { code: '.a { background: color-mix(in oklab, var(--scrim) calc(«42%» * var(--shown)), transparent); }' },
        'a length inside transform arithmetic': { code: '.a { translate: 0 calc((var(--shown) - 1) * «4px»); }' },
        'motion in a fallback and a conditional branch': { code: '.a { transition: opacity var(--fade, «100ms»); animation-duration: if(media(prefers-reduced-motion: reduce): 0s; else: «.2s»); }' },
        'escaped property and uppercase unit': { code: String.raw`.a { border-rad\000069us: «10PX»; }`, messages: /"10PX" in property "border-radius"/v },
    },
});

testRule('no-redundant-references', {
    accept: {
        'inherited alias over a child-redefined property': '.parent { --alias: var(--base); } .child { --base: 8px; width: var(--alias); }',
        'custom media alias referencing another custom media': '@custom-media --sidebar (--wide); @custom-media --wide (width > 48rem);',
        'local assignment targeting a typed parameter': '@function --scale(--factor, --m <number>) { --m: var(--factor); result: var(--m); }',
        'local forwarding a parameter with a fallback': '@function --scale(--factor) { --m: var(--factor, 2); result: var(--m); }',
        'local overridden inside a conditional @media rule': '@function --scale(--factor) { --m: var(--factor); @media (width > 48rem) { --m: 2; } result: var(--m); }',
        'local passed into a dashed function call': '@function --scale(--factor) { --m: var(--factor); result: --read(var(--m)); }',
        'local alongside a dynamic var(var(...)) lookup': '@function --scale(--factor) { --m: var(--factor); result: calc(var(--m) + var(var(--key))); }',
        'local inspected by a style() query': '@function --scale(--factor) { --m: var(--factor); result: if(style(--m: 1): var(--m); else: 0); }',
        'mutually cyclic locals read with a fallback': '@function --scale() { --factor: var(--m); --m: var(--factor); result: var(--m, 2); }',
    },
    reject: {
        'collapses an immediate repeat while preserving case differences and fallback arithmetic': {
            code: '.a { width: var(--width, «var(--width, 2px)»); max-width: var(--Width, var(--width, 30px)); min-width: var(--width, max(var(--width), 5px)); }',
            messages: /repeats the lookup of "--width"/v,
            fixed: '.a { width: var(--width, 2px); max-width: var(--Width, var(--width, 30px)); min-width: var(--width, max(var(--width), 5px)); }',
        },
        'escaped repeated var() with an empty fallback': { code: String.raw`.a { width: var(--wide, «V\41 R(--w\69 de,)»); }`, fixed: '.a { width: var(--wide, ); }' },
        'a comment inside a forwarding local stays with its binding': { code: '@function --size(--n) { --x: «var(/* source */ --n)»; result: var(--x); }' },
        'function local forwarding a parameter unchanged': { code: '@function --scale(--factor <number>) { --m: «var(--factor)»; result: calc(2 * var(--m)); }', messages: /"--m" forwards "--factor"/v, fixed: '@function --scale(--factor <number>) { result: calc(2 * var(--factor)); }' },
        'function local forwarding another local unchanged': { code: '@function --scale() { --factor: 3; --m: «var(--factor)»; result: calc(2 * var(--m)); }', fixed: '@function --scale() { --factor: 3; result: calc(2 * var(--factor)); }' },
    },
});

testRule('no-shadow-root-at-property', {
    accept: {
        'document @property registration': '@property --x { syntax: "<number>"; inherits: false; initial-value: 0; } .a { opacity: 1; }',
        'document @property alongside ::part selector': '@property --tone { syntax: "<color>"; inherits: false; initial-value: black; } x-card::part(title) { color: var(--tone); }',
        'shared document and shadow stylesheet with @property': ':root, :host { color: red; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
    },
    reject: { '@property inside :host shadow stylesheet': { code: ':host { display: block; } «@property --tone { syntax: "<color>"; inherits: false; initial-value: black; }»', messages: /@property "--tone"/v } },
});

testRule('no-shadow-root-at-property', { setting: [true, { allowSharedSheets: String.raw`/shared\.css$/` }], file: '/repo/shared.css', accept: { 'a registration in a sheet allowSharedSheets matches': ':host { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }' } });

testRule('no-shadow-root-at-property', {
    setting: [true, { allowSharedSheets: [String.raw`/shared\.css$/`] }],
    file: '/repo/local.css',
    reject: { 'a registration in a sheet allowSharedSheets leaves out': { code: ':host { display: block; } «@property --tone { syntax: "<color>"; inherits: false; initial-value: black; }»', messages: /@property "--tone"/v } },
});

testRule('no-unknown-references', {
    setting: [true, { ignoreCustomProperties: [/^--runtime$/gv, '/--host/uy'] }],
    accept: { 'stateful global and sticky regex patterns matching repeated occurrences': '.a { margin: var(--runtime) var(--runtime); padding: var(--host) var(--host); }' },
    reject: { 'sticky regex pattern anchored to the first character': { code: '.a { padding: var(«--not--host»); }', messages: /unknown custom property "--not--host"/v } },
});

testRule('no-unknown-references', {
    setting: [true, { ignoreCustomProperties: ['--viewport-height', '/^--ext-/'] }],
    accept: {
        'custom property declared in sheet': ':root { --ink: black; } .a { color: var(--ink); }',
        'custom property registered via @property': '@property --tier { syntax: "<integer>"; inherits: false; initial-value: 0; } .a { opacity: if(style(--tier > 0): 1; else: 0); }',
        'fallback-guarded var()': '.a { aspect-ratio: var(--ratio, 1); }',
        'ignored custom properties matching exact name or regex': '.a { block-size: var(--viewport-height); inline-size: var(--ext-w); }',
        '@function parameter and local custom property': '@function --double(--n <number>) returns <number> { --factor: 2; result: calc(var(--n) * var(--factor)); }',
        'nested @function reading caller parameters and locals across call frames': '@function --scale(--n) { --factor: 2; result: --forward(); } @function --forward() { result: --multiply(); } @function --multiply() { result: calc(var(--n) * var(--factor)); } .a { z-index: --scale(3); }',
        'parameter default reading a later parameter and body reading a conditional local': '@function --scale(--base: var(--step), --step: 2) { @media (width > 0px) { --local: var(--base); } result: var(--local); }',
        'escaped names across @property lists, declarations, and var() calls': String.raw`@property --first, --\73 econd { syntax: "<length>"; inherits: false; initial-value: 1px; } :root { --\74 hird: 1px; } .a { margin: v\61 r(\2d \2d second) var(--third); }`,
        'dashed custom-ident on right-hand side of style() equality': ':root { --mode: --compact; } @container style(--mode: --compact) { .a { display: block; } }',
        '@container inside @function reading function parameters': '@function --adaptive(--mode) { @container style(--mode: compact) { result: 1; } result: 0; }',
    },
    reject: {
        'unknown property inside attr() fallback': { code: '.a { width: attr(data-width px, var(«--missing»)); }', messages: /unknown custom property "--missing"/v },
        'unknown property used as computed var() name': { code: '.a { width: var(var(«--name»)); }', messages: /unknown custom property "--name"/v },
        'unknown property inside var() fallback': { code: '.a { color: var(--opt, var(«--missing»)); }', messages: /unknown custom property "--missing"/v },
        'unknown property in @container style() query': { code: '@container style(«--unknown-mode»: compact) { .a { display: block; } }', messages: /unknown custom property "--unknown-mode"/v },
        'unknown var() operands inside style() math range query': { code: '.a { opacity: if(style(abs(var(«--missing-a»)) > var(«--missing-b»)): 1; else: 0); }', messages: [/unknown custom property "--missing-a"/v, /unknown custom property "--missing-b"/v] },
        '@function local property referenced from a sibling rule': { code: '@function --f(--n <number>) { --local: 1; result: var(--n); } .a { z-index: var(«--local»); }', messages: /unknown custom property "--local"/v },
    },
});

testRule('no-unknown-references', {
    setting: [true, { ignoreCustomMedia: ['--external'] }],
    accept: {
        'declared @custom-media used in @media': '@custom-media --wide (width >= 48rem); @media (--wide) { .a { display: grid; } }',
        'declared boolean @custom-media used in if(media())': '@custom-media --flag true; .a { display: if(media(--flag): grid; else: block); }',
        'custom media query after @import layer and supports qualifiers': '@custom-media --wide (width > 48rem); @import "screen.css" layer(layout) supports(display: grid) screen and (--wide);',
        'escaped case-sensitive custom media reference': String.raw`@custom-media --Wide (width > 48rem); @media (--W\69 de) { .a { display: grid; } }`,
        'invalid mixed and/or media query deferred to grammar rule': '@media (--missing) and (width > 0px) or (height > 0px) { .a { display: block; } }',
        'ignored custom media query': '@media (--external) { .a { display: block; } }',
        'non-circular custom media alias': '@custom-media --wide (width > 20rem); @custom-media --sidebar (--wide); @media (--sidebar) {}',
        'later non-cyclic definition overriding an earlier cycle': '@custom-media --a (--b); @custom-media --b (--a); @custom-media --a true;',
    },
    reject: {
        'circular @custom-media definitions including self-cycles': {
            code: `@custom-media «--a» (width > 20rem) and (--b);
@custom-media «--b» (not (--a));
@custom-media «--self» (--self);`,
            messages: [/"--a".*circular/v, /"--b".*circular/v, /"--self".*circular/v],
        },
        'unknown custom media in @import, @custom-media, and inline if(media())': {
            code: `@import "style.css" («--missing»);
@custom-media --alias («--missing»);
.a { height: if(media(«--missing»): 0; else: 1px); }`,
            messages: [/unknown custom media query "--missing"/v, /unknown custom media query "--missing"/v, /unknown custom media query "--missing"/v],
        },
        'unknown custom media with escaped leading dashes decoded in diagnostic': { code: String.raw`@media («\2d \2d Missing») { .a { display: block; } }`, messages: /unknown custom media query "--Missing"/v },
        'unknown custom media inside a function parameter default': { code: String.raw`@function --f(--size: if(M\45 DIA(«--missing»): 0; else: 1)) { result: var(--size); }`, messages: /unknown custom media query "--missing"/v },
        'unknown custom media inside compound and negated @media query': { code: '@media screen and («--missing-a») and (not («--missing-b»)) { .a { display: grid; } }', messages: [/unknown custom media query "--missing-a"/v, /unknown custom media query "--missing-b"/v] },
    },
});

testRule('no-unknown-references', {
    setting: [true, { ignoreFunctions: ['--ignored'] }],
    accept: {
        'zero-argument custom function': '@function --flat() { result: 1; } .a { z-index: --flat(); }',
        'optional parameter omitted or provided': '@function --pad(--a <length>, --b <length>: 0px) { result: calc(var(--a) + var(--b)); } .a { padding: --pad(4px); margin: --pad(4px, 8px); }',
        'supplied argument resolving to guaranteed-invalid recovered by body fallback': '@function --pick(--n <number>) { result: var(--n, 2); } :root { --absent: initial; } .a { z-index: --pick(var(--absent)); }',
        'trailing comma outside argument list': '@function --take(--size <length>) { result: var(--size); } .a { width: --take(1px,); }',
        'curly-braced comma list passed as one argument': '@function --pick(--list) { result: var(--list); } .a { padding: --pick({ 1px, 2px }); }',
        'ignored custom function': '.a { padding: --ignored(1px); }',
    },
    reject: {
        'unknown dashed function': { code: '.a { padding: «--missing(4px)»; }', messages: /unknown custom function "--missing\(\)"/v },
        'missing required argument': { code: '@function --step(--n <number>) { result: var(--n); } .a { z-index: «--step()»; }', messages: /"--step\(\)" expects 1 argument\(s\), received 0/v },
        'omitted required argument rejected even when body has a var() fallback': { code: '@function --step(--n <number>) { result: var(--n, 2); } .a { z-index: «--step()»; }', messages: /"--step\(\)" expects 1 argument\(s\), received 0/v },
        'too many arguments for function with optional parameter': { code: '@function --pad(--a <length>, --b <length>: 0px) { result: var(--a); } .a { padding: «--pad(1px, 2px, 3px)»; }', messages: /"--pad\(\)" expects 1\.\.2 argument\(s\), received 3/v },
        'earlier default parameter does not satisfy a later required parameter': { code: '@function --f(--first: 0, --required) { result: var(--required); } .a { padding: «--f(1)»; }', messages: /"--f\(\)" expects 2 argument\(s\), received 1/v },
        'argument count no overload takes': { code: '@function --step(--n) { result: var(--n); } @media (width > 0px) { @function --step(--n, --m) { result: var(--n); } } .a { z-index: «--step()»; }', messages: /"--step\(\)" expects 1 or 2 argument\(s\), received 0/v },
        'malformed argument mixing tokens with a curly block': { code: '@function --step(--n) { result: var(--n); } .a { padding: «--step(1px { 2px })»; }', messages: /"--step\(\)" has malformed arguments/v },
    },
});

testRule('no-unknown-references', {
    accept: {
        'argument matching one branch of a union type': '@function --ink(--tone type(<color> | <percentage>)) returns <color> { result: currentColor; } .a { color: --ink(40%); }',
        'mismatched argument falling back to parameter default': '@function --length(--offset <length>: 1px) { result: var(--offset); } .a { width: --length(red); }',
        'mismatched argument falling back to var() fallback in result': '@function --length(--offset <length>) { result: var(--offset, 1px); } .a { width: --length(red); }',
        'unused parameter with mismatched argument': '@function --length(--offset <length>) { result: 1px; } .a { width: --length(red); }',
        'conditional @function overload accepting an alternate argument type': '@function --adapt(--arg <length>) { result: var(--arg); } @media (width > 0px) { @function --adapt(--arg <color>) { result: var(--arg); } } .a { width: --adapt(4px); color: --adapt(red); }',
        'unresolved runtime var(), attr(), and CSS-wide keywords': String.raw`@function --size(--default <length>: inherit) returns <length> { result: if(media(width > 0px): var(--default); else: 0px); } :root { --wide: 10px; } .a { width: --size(v\61 r(--wide)); height: --size(attr(data-height type(<length>))); }`,
    },
    reject: {
        'parameter default mismatching its declared type': { code: '@function --paint(«--ink <color>: 1px») returns <length> { result: var(--ink); } .a { padding: --paint(red); }', messages: /Default for "--ink" in "--paint\(\)" does not match "<color>"/v },
        'argument matching no conditional overload': { code: '@function --adapt(--arg <length>) { result: var(--arg); } @media (width > 0px) { @function --adapt(--arg <color>) { result: var(--arg); } } .a { transition-duration: «--adapt(2s)»; }', messages: /"--adapt\(\)" match none of its declared signatures/v },
        'extra tokens after an otherwise valid typed argument': {
            code: `@function --paint(--ink <color>) returns <color> { result: var(--ink); }
.a { color: --paint(«red blue»); }`,
            messages: /Argument "--ink" in "--paint\(\)" does not match "<color>"/v,
        },
        'concrete return value mismatching declared return type': { code: '@function --paint(--ink <color>) returns <length> { result: «rgb(0 0 0)»; } .a { padding: --paint(red); }', messages: /Result of "--paint\(\)" does not match "<length>"/v },
    },
});

describe('taraz/no-unknown-references beside reference files', () => {
    it('checks a signature once when its own sheet is listed as a reference file', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-own-reference-'));
        const sheet = join(scratch.path, 'function.css');
        writeFileSync(sheet, '@function --step(--length <length>) { result: var(--length); } .a { width: --step(red); }', 'utf-8');
        const { results } = await stylelint.lint({ files: [sheet], config: { plugins: [...plugin.plugins], referenceFiles: [sheet], rules: { 'taraz/no-unknown-references': true } } });

        expect(results.flatMap(({ warnings }) => warnings.map(({ text }) => text))).toStrictEqual([expect.stringContaining('Argument "--length" in "--step()" does not match "<length>"')]);
    });

    it('detects custom media cycles across reference files without assuming cascade order', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-media-cycle-'));
        const reference = join(scratch.path, 'media.css');
        writeFileSync(reference, '@custom-media --b (--a); @custom-media --c (--d); @custom-media --d (--c);', 'utf-8');
        const { results } = await stylelint.lint({ code: '@custom-media --a (--b); @custom-media --c true;', config: { plugins: [...plugin.plugins], referenceFiles: [reference], rules: { 'taraz/no-unknown-references': true } } });

        expect(results.flatMap(({ warnings }) => warnings.map(({ text }) => text))).toStrictEqual([expect.stringMatching(/"--a".*circular/v)]);
    });
});

testRule('require-typed-property', {
    setting: [true, { registeredProperties: ['--js-registered'] }],
    accept: {
        'typed @property with a comment in the prelude': '@property --tier /* comment */ { syntax: "<integer>"; initial-value: 0; } .a { transition: --tier 200ms; }',
        'typed shorthand registration with a compound syntax': '@property --tier type(<length> | <percentage>): 0px; .a { transition: --tier 200ms; }',
        'typed registration without initial-value': '@property --tier { syntax: "<integer>"; } .a { transition: --tier 200ms; }',
        'conditional untyped registration alongside top-level typed registration': '@property --tier <integer>: 0; @media (width > 10px) { @property --tier; } .a { transition: --tier 200ms; }',
        'unregistered custom property animated discretely in @keyframes': '@keyframes highlight { from { --ink: blue; } to { --ink: green; } } .a { animation: highlight 1s; color: var(--ink); }',
        'unregistered numeric operands in @container style()': '.panel { --count: 2; } @container style(mod(var(--count), 2) = 0) { .a { display: grid; } }',
        'unregistered numeric operands in escaped inline style()': String.raw`.a { --tier: 1; opacity: if(st\79le(--tier > 0): 1; else: 0); }`,
        'allow-discrete transition on unregistered property': '.a { transition: --state 200ms allow-discrete; }',
        'important all reset canceling a later normal transition': '.a { all: initial !important; transition: --state 200ms; }',
        'important allow-discrete longhand beating a later normal shorthand': '.a { transition-behavior: allow-discrete !important; transition: --state 200ms; }',
        'property listed in registeredProperties option': '.a { transition: --js-registered 200ms; }',
        'viewport units in @property initial-value': '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100dvb; }',
        'viewport calc() expression in @property initial-value': '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: calc(100vh - 10px); }',
        'block @property var() initial-value deferred to native rule': '@property --gap { syntax: "<length>"; inherits: false; initial-value: var(--space, 1em); }',
    },
    reject: {
        'all reset clearing transition-behavior while keeping important transition-property': {
            code: `.a { transition-behavior: allow-discrete;
transition-property: «--state» !important;
all: unset; transition-duration: 200ms; }`,
            messages: /transition "--state" in transition-property/v,
        },
        'transition-behavior matched by slot position in transition-property list': { code: '.a { transition-property: --color, «--step»; transition-behavior: allow-discrete, normal; }', messages: /transition "--step" in transition-property/v },
        'universal untyped @property in normal transition': { code: '@property --step; .a { transition: «--step» 200ms; }', messages: /transition "--step" in transition(?!-)/v },
        'later transition shorthand resetting earlier allow-discrete longhand': { code: '.a { transition-behavior: allow-discrete; transition: «--step» 200ms; }', messages: /transition "--step" in transition(?!-)/v },
        'later normal transition-behavior overriding shorthand allow-discrete': { code: '.a { transition: «--step» 200ms allow-discrete; transition-behavior: normal; }', messages: /transition "--step" in transition(?!-)/v },
        'escaped leading hyphen in unregistered transition target decoded in diagnostic': { code: String.raw`.a { transition: «\2d-tilt» 200ms; }`, messages: /transition "--tilt" in transition(?!-)/v },
        'commented allow-discrete ignored on unregistered transition': { code: '.a { transition: «--progress» 200ms; transition-behavior: normal /* allow-discrete */; }', messages: /transition "--progress" in transition(?!-)/v },
        'container unit in @property initial-value': { code: '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: «100cqb»; }', messages: /"--hero-h" initial-value "100cqb": must be computationally independent/v },
        'font-relative unit in shorthand @property initial-value': { code: '@property --gap <length>: «1rem»;', messages: /"--gap" initial-value "1rem": must be computationally independent/v },
        'var() dependency in shorthand @property initial-value': { code: '@property --gap <length>: «var(--x)»;', messages: /"--gap" initial-value "var\(--x\)": must be computationally independent/v },
        'CSS-wide keyword in @property syntax alternative': { code: '@property --gap { syntax: «"inherit | <length>"»; }', messages: /"--gap" syntax "inherit \| <length>"/v },
        'initial-value mismatching registered @property syntax': { code: '@property --gap { syntax: "<length>"; initial-value: «red»; }', messages: /"--gap" does not match "<length>"/v },
    },
});
