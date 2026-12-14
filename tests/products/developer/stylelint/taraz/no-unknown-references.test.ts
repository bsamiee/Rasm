import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-unknown-references', {
    setting: [true, { ignoreCustomProperties: [/^--runtime$/gu, '/--host/uy'] }],
    accept: {
        'a stateful pattern matches each occurrence': '.a { margin: var(--runtime) var(--runtime); padding: var(--host) var(--host); }',
    },
    reject: {
        'a sticky pattern matches from the first character': { code: '.a { padding: var(«--not--host»); }', text: 'Unexpected unknown custom property "--not--host"' },
    },
});

testRule('no-unknown-references', {
    setting: [true, { ignoreCustomProperties: ['--viewport-height', '/^--ext-/'] }],
    accept: {
        'declared in sheet': ':root { --ink: black; } .a { color: var(--ink); }',
        'declared via @property': '@property --tier { syntax: "<integer>"; inherits: false; initial-value: 0; } .a { opacity: if(style(--tier > 0): 1; else: 0); }',
        'fallback-guarded var()': '.a { aspect-ratio: var(--ratio, 1); }',
        'ignored runtime property': '.a { block-size: var(--viewport-height); inline-size: var(--ext-w); }',
        '@function parameter and local variable': '@function --double(--n <number>) returns <number> { --factor: 2; result: calc(var(--n) * var(--factor)); }',
        'nested function sees caller parameters and locals across multiple call frames': '@function --scale(--n) { --factor: 2; result: --forward(); } @function --forward() { result: --multiply(); } @function --multiply() { result: calc(var(--n) * var(--factor)); } .a { z-index: --scale(3); }',
        'parameter default can read a later parameter and the body can read a conditional local': '@function --scale(--base: var(--step), --step: 2) { @media (width > 0px) { --local: var(--base); } result: var(--local); }',
        'normalizes escapes in declarations, all registered names, and var() calls': String.raw`@property --first, --\73 econd { syntax: "<length>"; inherits: false; initial-value: 1px; } :root { --\74 hird: 1px; } .a { margin: v\61 r(\2d \2d second) var(--third); }`,
        'dashed custom-ident value on RHS of style() equality is not a custom property reference': ':root { --mode: --compact; } @container style(--mode: --compact) { .a { display: block; } }',
        '@container inside @function sees function scope parameters': '@function --adaptive(--mode) { @container style(--mode: compact) { result: 1; } result: 0; }',
    },
    reject: {
        'reads variables inside an attribute fallback': { code: '.a { width: attr(data-width px, var(«--missing»)); }', text: 'Unexpected unknown custom property "--missing"' },
        'reports the direct read used as a computed property name': { code: '.a { width: var(var(«--name»)); }', text: 'Unexpected unknown custom property "--name"' },
        'unknown property inside var() fallback': { code: '.a { color: var(--opt, var(«--missing»)); }', text: 'Unexpected unknown custom property "--missing"' },
        'unknown property in @container style(...)': { code: '@container style(«--unknown-mode»: compact) { .a { display: block; } }', text: 'Unexpected unknown custom property "--unknown-mode"' },
        'unknown var() inside math function in style() range query': { code: '.a { opacity: if(style(abs(var(«--missing-a»)) > var(«--missing-b»)): 1; else: 0); }', text: ['Unexpected unknown custom property "--missing-a"', 'Unexpected unknown custom property "--missing-b"'] },
        '@function local variable does not leak to sibling rules': { code: '@function --f(--n <number>) { --local: 1; result: var(--n); } .a { z-index: var(«--local»); }', text: 'Unexpected unknown custom property "--local"' },
    },
});

testRule('no-unknown-references', {
    setting: [true, { ignoreCustomMedia: ['--external'] }],
    accept: {
        'declared @custom-media in @media': '@custom-media --wide (width >= 48rem); @media (--wide) { .a { display: grid; } }',
        'declared boolean @custom-media in if(media())': '@custom-media --flag true; .a { display: if(media(--flag): grid; else: block); }',
        'resolves a media query after import qualifiers': '@custom-media --wide (width > 48rem); @import "screen.css" layer(layout) supports(display: grid) screen and (--wide);',
        'decodes escaped, case-sensitive custom media references': String.raw`@custom-media --Wide (width > 48rem); @media (--W\69 de) { .a { display: grid; } }`,
        'leaves an invalid query to the media grammar rule': '@media (--missing) and (width > 0px) or (height > 0px) { .a { display: block; } }',
        'ignored custom media': '@media (--external) { .a { display: block; } }',
        'native media aliases can express distinct policy names': '@custom-media --wide (width > 20rem); @custom-media --sidebar (--wide); @media (--sidebar) {}',
        'the last definition replaces the previous cycle': '@custom-media --a (--b); @custom-media --b (--a); @custom-media --a true;',
    },
    reject: {
        'circular custom media definitions through boolean queries': {
            code: `@custom-media «--a» (width > 20rem) and (--b);
@custom-media «--b» (not (--a));
@custom-media «--self» (--self);`,
            text: ['Custom media query "--a" participates in a circular definition', 'Custom media query "--b" participates in a circular definition', 'Custom media query "--self" participates in a circular definition'],
        },
        'unknown @media custom query': { code: '@media («--missing-mq») { .a { display: grid; } }', text: 'Unexpected unknown custom media query "--missing-mq"' },
        'unknown inline if(media(--x))': { code: '.a { display: if(media(«--missing-inline»): grid; else: block); }', text: 'Unexpected unknown custom media query "--missing-inline"' },
        'unknown custom media in an import, another custom media, and an inline query': {
            code: `@import "style.css" («--missing»);
@custom-media --alias («--missing»);
.a { height: if(media(«--missing»): 0; else: 1px); }`,
            text: ['Unexpected unknown custom media query "--missing"', 'Unexpected unknown custom media query "--missing"', 'Unexpected unknown custom media query "--missing"'],
        },
        'reports escapes for the dashes of a missing custom query': { code: String.raw`@media («\2d \2d Missing») { .a { display: block; } }`, text: 'Unexpected unknown custom media query "--Missing"' },
        'unknown media query in a function parameter default': { code: String.raw`@function --f(--size: if(M\45 DIA(«--missing»): 0; else: 1)) { result: var(--size); }`, text: 'Unexpected unknown custom media query "--missing"' },
        'unknown custom media inside compound query with negation': { code: '@media screen and («--missing-a») and (not («--missing-b»)) { .a { display: grid; } }', text: ['Unexpected unknown custom media query "--missing-a"', 'Unexpected unknown custom media query "--missing-b"'] },
    },
});

testRule('no-unknown-references', {
    setting: [true, { ignoreFunctions: ['--ignored'] }],
    accept: {
        '0-argument function': '@function --flat() { result: 1; } .a { z-index: --flat(); }',
        'optional default parameter omitted or provided': '@function --pad(--a <length>, --b <length>: 0px) { result: calc(var(--a) + var(--b)); } .a { padding: --pad(4px); margin: --pad(4px, 8px); }',
        'the result can recover a supplied argument that resolves to the guaranteed-invalid value': '@function --pick(--n <number>) { result: var(--n, 2); } :root { --absent: initial; } .a { z-index: --pick(var(--absent)); }',
        'a trailing comma is outside the argument list': '@function --take(--size <length>) { result: var(--size); } .a { width: --take(1px,); }',
        'curly-braced comma list counts as one argument': '@function --pick(--list) { result: var(--list); } .a { padding: --pick({ 1px, 2px }); }',
        'ignored function': '.a { padding: --ignored(1px); }',
    },
    reject: {
        'unknown dashed function': { code: '.a { padding: «--missing(4px)»; }', text: 'Unexpected unknown custom function "--missing()"' },
        'missing required argument': { code: '@function --step(--n <number>) { result: var(--n); } .a { z-index: «--step()»; }', text: 'Custom function "--step()" expects 1 argument(s), received 0' },
        'the browser refuses an omitted argument before evaluating a fallback in the function body': { code: '@function --step(--n <number>) { result: var(--n, 2); } .a { z-index: «--step()»; }', text: 'Custom function "--step()" expects 1 argument(s), received 0' },
        'too many arguments with default range': { code: '@function --pad(--a <length>, --b <length>: 0px) { result: var(--a); } .a { padding: «--pad(1px, 2px, 3px)»; }', text: 'Custom function "--pad()" expects 1..2 argument(s), received 3' },
        'an earlier default cannot fill a later required parameter': { code: '@function --f(--first: 0, --required) { result: var(--required); } .a { padding: «--f(1)»; }', text: 'Custom function "--f()" expects 2 argument(s), received 1' },
        'malformed arguments with mixed curly block': { code: '@function --step(--n) { result: var(--n); } .a { padding: «--step(1px { 2px })»; }', text: 'Custom function "--step()" has malformed arguments' },
    },
});

testRule('no-unknown-references', {
    accept: {
        'matches either arm of a declared CSS type': '@function --ink(--tone type(<color> | <percentage>)) returns <color> { result: currentColor; } .a { color: --ink(40%); }',
        'a failed type match can use the parameter default': '@function --length(--offset <length>: 1px) { result: var(--offset); } .a { width: --length(red); }',
        'a failed type match can use a var() fallback in the result': '@function --length(--offset <length>) { result: var(--offset, 1px); } .a { width: --length(red); }',
        'an unused parameter cannot invalidate a concrete result': '@function --length(--offset <length>) { result: 1px; } .a { width: --length(red); }',
        'uses a possible conditional definition with a different argument type': '@function --adapt(--arg <length>) { result: var(--arg); } @media (width > 0px) { @function --adapt(--arg <color>) { result: var(--arg); } } .a { width: --adapt(4px); color: --adapt(red); }',
        'leaves runtime substitution and CSS-wide values unresolved': String.raw`@function --size(--default <length>: inherit) returns <length> { result: if(media(width > 0px): var(--default); else: 0px); } :root { --wide: 10px; } .a { width: --size(v\61 r(--wide)); height: --size(attr(data-height type(<length>))); }`,
    },
    reject: {
        'mismatched default has the parameter span': { code: '@function --paint(«--ink <color>: 1px») returns <length> { result: var(--ink); } .a { padding: --paint(red); }', text: 'Default for "--ink" in "--paint()" does not match "<color>"' },
        'rejects extra tokens after an otherwise valid argument': {
            code: `@function --paint(--ink <color>) returns <color> { result: var(--ink); }
.a { color: --paint(«red blue»); }`,
            text: 'Argument "--ink" in "--paint()" does not match "<color>"',
        },
        'rejects a concrete color result under a length contract': { code: '@function --paint(--ink <color>) returns <length> { result: «rgb(0 0 0)»; } .a { padding: --paint(red); }', text: 'Result of "--paint()" does not match "<length>"' },
    },
});
