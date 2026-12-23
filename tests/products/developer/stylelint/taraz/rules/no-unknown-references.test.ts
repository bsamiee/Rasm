import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import stylelint from 'stylelint';
import plugin from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';
import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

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
