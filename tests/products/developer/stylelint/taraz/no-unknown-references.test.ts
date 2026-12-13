import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/no-unknown-references';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });

testRule({
    description: 'matches each runtime property independently of earlier regex matches',
    config: [true, { ignoreCustomProperties: [/^--runtime$/gu, '/--host/uy'] }],
    accept: [{ code: '.a { margin: var(--runtime) var(--runtime); padding: var(--host) var(--host); }' }],
    reject: [
        {
            code: '.a { padding: var(--not--host); }',
            message: `Unexpected unknown custom property "--not--host" (${RULE_NAME})`,
            line: 1,
            column: 19,
            endLine: 1,
            endColumn: 30,
        },
    ],
});

testRule({
    description: 'verifies var() and style() references against sheet, @property, @function scope, and ignoreCustomProperties',
    config: [true, { ignoreCustomProperties: ['--viewport-height', '/^--ext-/'] }],
    accept: [
        { description: 'declared in sheet', code: ':root { --ink: black; } .a { color: var(--ink); }' },
        { description: 'declared via @property', code: '@property --tier { syntax: "<integer>"; inherits: false; initial-value: 0; } .a { opacity: if(style(--tier > 0): 1; else: 0); }' },
        { description: 'fallback-guarded var()', code: '.a { aspect-ratio: var(--ratio, 1); }' },
        { description: 'ignored runtime property', code: '.a { block-size: var(--viewport-height); inline-size: var(--ext-w); }' },
        { description: '@function parameter and local variable', code: '@function --double(--n <number>) returns <number> { --factor: 2; result: calc(var(--n) * var(--factor)); }' },
        { description: 'nested function sees caller parameters and locals across multiple call frames', code: '@function --scale(--n) { --factor: 2; result: --forward(); } @function --forward() { result: --multiply(); } @function --multiply() { result: calc(var(--n) * var(--factor)); } .a { z-index: --scale(3); }' },
        { description: 'parameter default can read a later parameter and the body can read a conditional local', code: '@function --scale(--base: var(--step), --step: 2) { @media (width > 0px) { --local: var(--base); } result: var(--local); }' },
        { description: 'normalizes escapes in declarations, all registered names, and var() calls', code: String.raw`@property --first, --\73 econd { syntax: "<length>"; inherits: false; initial-value: 1px; } :root { --\74 hird: 1px; } .a { margin: v\61 r(\2d \2d second) var(--third); }` },
        { description: 'dashed custom-ident value on RHS of style() equality is not a custom property reference', code: ':root { --mode: --compact; } @container style(--mode: --compact) { .a { display: block; } }' },
        { description: '@container inside @function sees function scope parameters', code: '@function --adaptive(--mode) { @container style(--mode: compact) { result: 1; } result: 0; }' },
    ],
    reject: [
        {
            description: 'unknown var()',
            code: '.a { color: var(--missing); }',
            message: `Unexpected unknown custom property "--missing" (${RULE_NAME})`,
            line: 1,
            column: 17,
            endLine: 1,
            endColumn: 26,
        },
        {
            description: 'reads variables inside an attribute fallback',
            code: '.a { width: attr(data-width px, var(--missing)); }',
            message: `Unexpected unknown custom property "--missing" (${RULE_NAME})`,
            line: 1,
            column: 37,
            endLine: 1,
            endColumn: 46,
        },
        {
            description: 'reports the direct read used as a computed property name',
            code: '.a { width: var(var(--name)); }',
            message: `Unexpected unknown custom property "--name" (${RULE_NAME})`,
            line: 1,
            column: 21,
            endLine: 1,
            endColumn: 27,
        },
        {
            description: 'unknown property inside var() fallback',
            code: '.a { color: var(--opt, var(--missing)); }',
            message: `Unexpected unknown custom property "--missing" (${RULE_NAME})`,
            line: 1,
            column: 28,
            endLine: 1,
            endColumn: 37,
        },
        {
            description: 'unknown property in if(style(...))',
            code: '.a { color: if(style(--unknown-flag: 1): red; else: blue); }',
            message: `Unexpected unknown custom property "--unknown-flag" (${RULE_NAME})`,
            line: 1,
            column: 22,
            endLine: 1,
            endColumn: 36,
        },
        {
            description: 'unknown property in @container style(...)',
            code: '@container style(--unknown-mode: compact) { .a { display: block; } }',
            message: `Unexpected unknown custom property "--unknown-mode" (${RULE_NAME})`,
            line: 1,
            column: 18,
            endLine: 1,
            endColumn: 32,
        },
        {
            description: 'unknown var() inside math function in style() range query',
            code: '.a { opacity: if(style(abs(var(--missing-a)) > var(--missing-b)): 1; else: 0); }',
            warnings: [
                {
                    message: `Unexpected unknown custom property "--missing-a" (${RULE_NAME})`,
                    line: 1,
                    column: 32,
                    endLine: 1,
                    endColumn: 43,
                },
                {
                    message: `Unexpected unknown custom property "--missing-b" (${RULE_NAME})`,
                    line: 1,
                    column: 52,
                    endLine: 1,
                    endColumn: 63,
                },
            ],
        },
        {
            description: '@function local variable does not leak to sibling rules',
            code: '@function --f(--n <number>) { --local: 1; result: var(--n); } .a { z-index: var(--local); }',
            message: `Unexpected unknown custom property "--local" (${RULE_NAME})`,
            line: 1,
            column: 81,
            endLine: 1,
            endColumn: 88,
        },
    ],
});

testRule({
    description: 'checks @media and inline Chrome 158 if(media(--x)) against @custom-media declarations',
    config: [true, { ignoreCustomMedia: ['--external'] }],
    accept: [
        { description: 'declared @custom-media in @media', code: '@custom-media --wide (width >= 48rem); @media (--wide) { .a { display: grid; } }' },
        { description: 'declared boolean @custom-media in if(media())', code: '@custom-media --flag true; .a { display: if(media(--flag): grid; else: block); }' },
        { description: 'resolves a media query after import qualifiers', code: '@custom-media --wide (width > 48rem); @import "screen.css" layer(layout) supports(display: grid) screen and (--wide);' },
        { description: 'decodes escaped, case-sensitive custom media references', code: String.raw`@custom-media --Wide (width > 48rem); @media (--W\69 de) { .a { display: grid; } }` },
        { description: 'standard media features', code: '@media (prefers-reduced-motion: reduce) { .a { animation: none; } }' },
        { description: 'leaves an invalid query to the media grammar rule', code: '@media (--missing) and (width > 0px) or (height > 0px) { .a { display: block; } }' },
        { description: 'ignored custom media', code: '@media (--external) { .a { display: block; } }' },
        { description: 'native media aliases can express distinct policy names', code: '@custom-media --wide (width > 20rem); @custom-media --sidebar (--wide); @media (--sidebar) {}' },
        { description: 'the last definition replaces the previous cycle', code: '@custom-media --a (--b); @custom-media --b (--a); @custom-media --a true;' },
    ],
    reject: [
        {
            description: 'circular custom media definitions through boolean queries',
            code: '@custom-media --a (width > 20rem) and (--b);\n@custom-media --b (not (--a));\n@custom-media --self (--self);',
            warnings: [
                { message: `Custom media query "--a" participates in a circular definition (${RULE_NAME})`, line: 1, column: 15, endLine: 1, endColumn: 18 },
                { message: `Custom media query "--b" participates in a circular definition (${RULE_NAME})`, line: 2, column: 15, endLine: 2, endColumn: 18 },
                { message: `Custom media query "--self" participates in a circular definition (${RULE_NAME})`, line: 3, column: 15, endLine: 3, endColumn: 21 },
            ],
        },
        {
            description: 'unknown @media custom query',
            code: '@media (--missing-mq) { .a { display: grid; } }',
            message: `Unexpected unknown custom media query "--missing-mq" (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 21,
        },
        {
            description: 'unknown inline if(media(--x))',
            code: '.a { display: if(media(--missing-inline): grid; else: block); }',
            message: `Unexpected unknown custom media query "--missing-inline" (${RULE_NAME})`,
            line: 1,
            column: 24,
            endLine: 1,
            endColumn: 40,
        },
        {
            description: 'unknown custom media in an import, another custom media, and an inline query',
            code: ['@import "style.css" (--missing);', '@custom-media --alias (--missing);', '.a { height: if(media(--missing): 0; else: 1px); }'].join('\n'),
            warnings: [
                { message: `Unexpected unknown custom media query "--missing" (${RULE_NAME})`, line: 1, column: 22, endLine: 1, endColumn: 31 },
                { message: `Unexpected unknown custom media query "--missing" (${RULE_NAME})`, line: 2, column: 24, endLine: 2, endColumn: 33 },
                { message: `Unexpected unknown custom media query "--missing" (${RULE_NAME})`, line: 3, column: 23, endLine: 3, endColumn: 32 },
            ],
        },
        {
            description: 'reports escapes for the dashes of a missing custom query',
            code: String.raw`@media (\2d \2d Missing) { .a { display: block; } }`,
            message: `Unexpected unknown custom media query "--Missing" (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 24,
        },
        {
            description: 'unknown media query in a function parameter default',
            code: String.raw`@function --f(--size: if(M\45 DIA(--missing): 0; else: 1)) { result: var(--size); }`,
            message: `Unexpected unknown custom media query "--missing" (${RULE_NAME})`,
            line: 1,
            column: 35,
            endLine: 1,
            endColumn: 44,
        },
        {
            description: 'unknown custom media inside compound query with negation',
            code: '@media screen and (--missing-a) and (not (--missing-b)) { .a { display: grid; } }',
            warnings: [
                {
                    message: `Unexpected unknown custom media query "--missing-a" (${RULE_NAME})`,
                    line: 1,
                    column: 20,
                    endLine: 1,
                    endColumn: 31,
                },
                {
                    message: `Unexpected unknown custom media query "--missing-b" (${RULE_NAME})`,
                    line: 1,
                    column: 43,
                    endLine: 1,
                    endColumn: 54,
                },
            ],
        },
    ],
});

testRule({
    description: 'validates dashed custom function existence and argument arity',
    config: [true, { ignoreFunctions: ['--ignored'] }],
    accept: [
        { description: '0-argument function', code: '@function --flat() { result: 1; } .a { z-index: --flat(); }' },
        { description: 'optional default parameter omitted or provided', code: '@function --pad(--a <length>, --b <length>: 0px) { result: calc(var(--a) + var(--b)); } .a { padding: --pad(4px); margin: --pad(4px, 8px); }' },
        { description: 'the result can recover a supplied argument that resolves to the guaranteed-invalid value', code: '@function --pick(--n <number>) { result: var(--n, 2); } :root { --absent: initial; } .a { z-index: --pick(var(--absent)); }' },
        { description: 'a trailing comma is outside the argument list', code: '@function --take(--size <length>) { result: var(--size); } .a { width: --take(1px,); }' },
        { description: 'curly-braced comma list counts as one argument', code: '@function --pick(--list) { result: var(--list); } .a { padding: --pick({ 1px, 2px }); }' },
        { description: 'ignored function', code: '.a { padding: --ignored(1px); }' },
        { description: 'regular var() is not mistaken for a dashed function call', code: ':root { --ink: black; } .a { color: var(--ink); }' },
    ],
    reject: [
        {
            description: 'unknown dashed function',
            code: '.a { padding: --missing(4px); }',
            message: `Unexpected unknown custom function "--missing()" (${RULE_NAME})`,
            line: 1,
            column: 15,
            endLine: 1,
            endColumn: 29,
        },
        {
            description: 'missing required argument',
            code: '@function --step(--n <number>) { result: var(--n); } .a { z-index: --step(); }',
            message: `Custom function "--step()" expects 1 argument(s), received 0 (${RULE_NAME})`,
            line: 1,
            column: 68,
            endLine: 1,
            endColumn: 76,
        },
        {
            description: 'the browser refuses an omitted argument before evaluating a fallback in the function body',
            code: '@function --step(--n <number>) { result: var(--n, 2); } .a { z-index: --step(); }',
            message: `Custom function "--step()" expects 1 argument(s), received 0 (${RULE_NAME})`,
            line: 1,
            column: 71,
            endLine: 1,
            endColumn: 79,
        },
        {
            description: 'too many arguments with default range',
            code: '@function --pad(--a <length>, --b <length>: 0px) { result: var(--a); } .a { padding: --pad(1px, 2px, 3px); }',
            message: `Custom function "--pad()" expects 1..2 argument(s), received 3 (${RULE_NAME})`,
            line: 1,
            column: 86,
            endLine: 1,
            endColumn: 106,
        },
        {
            description: 'an earlier default cannot fill a later required parameter',
            code: '@function --f(--first: 0, --required) { result: var(--required); } .a { padding: --f(1); }',
            message: `Custom function "--f()" expects 2 argument(s), received 1 (${RULE_NAME})`,
            line: 1,
            column: 82,
            endLine: 1,
            endColumn: 88,
        },
        {
            description: 'malformed arguments with mixed curly block',
            code: '@function --step(--n) { result: var(--n); } .a { padding: --step(1px { 2px }); }',
            message: `Custom function "--step()" has malformed arguments (${RULE_NAME})`,
            line: 1,
            column: 59,
            endLine: 1,
            endColumn: 78,
        },
    ],
});

testRule({
    description: 'matches concrete function values against their CSS types',
    config: true,
    accept: [
        { description: 'matches either arm of a declared CSS type', code: '@function --ink(--tone type(<color> | <percentage>)) returns <color> { result: currentColor; } .a { color: --ink(40%); }' },
        { description: 'a failed type match can use the parameter default', code: '@function --length(--offset <length>: 1px) { result: var(--offset); } .a { width: --length(red); }' },
        { description: 'a failed type match can use a var() fallback in the result', code: '@function --length(--offset <length>) { result: var(--offset, 1px); } .a { width: --length(red); }' },
        { description: 'an unused parameter cannot invalidate a concrete result', code: '@function --length(--offset <length>) { result: 1px; } .a { width: --length(red); }' },
        { description: 'uses a possible conditional definition with a different argument type', code: '@function --adapt(--arg <length>) { result: var(--arg); } @media (width > 0px) { @function --adapt(--arg <color>) { result: var(--arg); } } .a { width: --adapt(4px); color: --adapt(red); }' },
        {
            description: 'leaves runtime substitution and CSS-wide values unresolved',
            code: String.raw`@function --size(--default <length>: inherit) returns <length> { result: if(media(width > 0px): var(--default); else: 0px); } :root { --wide: 10px; } .a { width: --size(v\61 r(--wide)); height: --size(attr(data-height type(<length>))); }`,
        },
    ],
    reject: [
        {
            description: 'mismatched default has the parameter span',
            code: '@function --paint(--ink <color>: 1px) returns <length> { result: var(--ink); } .a { padding: --paint(red); }',
            message: `Default for "--ink" in "--paint()" does not match "<color>" (${RULE_NAME})`,
            line: 1,
            column: 19,
            endLine: 1,
            endColumn: 37,
        },
        {
            description: 'rejects extra tokens after an otherwise valid argument',
            code: ['@function --paint(--ink <color>) returns <color> { result: var(--ink); }', '.a { color: --paint(red blue); }'].join('\n'),
            message: `Argument "--ink" in "--paint()" does not match "<color>" (${RULE_NAME})`,
            line: 2,
            column: 21,
            endLine: 2,
            endColumn: 29,
        },
        {
            description: 'rejects a concrete color result under a length contract',
            code: '@function --paint(--ink <color>) returns <length> { result: rgb(0 0 0); } .a { padding: --paint(red); }',
            message: `Result of "--paint()" does not match "<length>" (${RULE_NAME})`,
            line: 1,
            column: 61,
            endLine: 1,
            endColumn: 71,
        },
    ],
});
