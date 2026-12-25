import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-invalid-math', {
    accept: {
        'the same sums with a unit': '.a { width: calc(100% - 2px); height: calc(1rem + 2px); rotate: calc(1deg + 2deg); }',
        'a sum of numbers and a product with one': '.a { line-height: calc(1 + 0.5); width: calc((1 + 2) * 1px); }',
        'values a browser fills in later': '.a { width: calc(var(--a) + 2); height: calc(env(x) + 2); z-index: calc(1 + sibling-index()); color: oklch(from red calc(l + 0.1) c h); }',
    },
    reject: {
        'a number beside a percentage, a length and an angle': { code: '.a { width: calc(«100% - 2»); height: calc(«1rem + 2»); rotate: calc(«1deg + 2»); }', messages: [/Browsers drop "100% - 2"/v, /"1rem \+ 2"/v, /"1deg \+ 2"/v] },
        'a zero and a constant without a unit': { code: '.a { width: calc(«1px + 0»); height: calc(«pi + 1px»); }' },
        'one sum per function, however deep': { code: '.a { width: max(1px, var(--x, calc(«1px + 2»)), calc(3px + 4)); }' },
        'a sum in a media query': { code: '@media (width > calc(«1rem + 2»)) { .a { color: red; } }' },
    },
});

testRule('no-nested-calc', {
    accept: {
        'parenthesized group inside calc()': '.a{width: calc(1px + (2px * 3));}',
        'parenthesized var() inside min()': '.a{width: min((var(--terms)), 10px);}',
        'calc() inside a var() fallback': '.a{width: calc(var(--width, calc(3px)));}',
        'direct sum inside calc-size()': '.a{width: calc-size(auto, size + 1px);}',
    },
    reject: {
        'calc() wrapping var() inside min() keeps grouping parentheses': { code: '.a{width: min(«calc(var(--terms))», 10px);}', messages: /inside min\(\)/v, fixed: '.a{width: min((var(--terms)), 10px);}' },
        'nested calc() wrappers around a comment': { code: '.a{width: min(«calc(1px)»/*keep*/, «calc(2px + «calc(3px)»)»);}', messages: [/inside calc\(\)/v, /inside min\(\)/v, /inside min\(\)/v], fixed: '.a{width: min(1px/*keep*/, 2px + (3px));}' },
        'nested calc() beside a stylelint-disable-next-line comment': {
            code: `.a{width: max(1px, «calc(5px)»,
/* stylelint-disable-next-line taraz/no-nested-calc */
calc(6px));}`,
            messages: /inside max\(\)/v,
            fixed: `.a{width: max(1px, 5px,
/* stylelint-disable-next-line taraz/no-nested-calc */
calc(6px));}`,
        },
        'grouped calc() inside calc-size()': { code: '.a{width: calc-size(auto, («calc(size + 1px)»));}', messages: /inside calc-size\(\)/v, fixed: '.a{width: calc-size(auto, (size + 1px));}' },
        'escaped calc() name inside a media query max()': { code: String.raw`@media (width < max(3px, «ca\6c c(100px)»)) {.a{color: red}}`, messages: /inside max\(\)/v, fixed: '@media (width < max(3px, 100px)) {.a{color: red}}' },
    },
});

testRule('prefer-short-functions', {
    accept: {
        'gradient toward another side': '.a { background: linear-gradient(to top, red, blue); }',
        'scale() with distinct axes': '.a { transform: scale(1, 2); }',
        'translate() along the block axis': '.a { transform: translate(0, 1px); }',
        'steps() that holds both ends': '.a { transition-timing-function: steps(1, jump-none); }',
        'cubic-bezier() without a keyword': '.a { transition-timing-function: cubic-bezier(0.2, 0, 0, 1); }',
        'min() outside max() where crossing bounds differ from clamp()': '.a { width: min(10px, max(20px, 5vw)); }',
        'max() with a third bound': '.a { width: max(1px, 2px, min(3px, 4px)); }',
        'max() with an unresolved var() floor': '.a { height: max(var(--floor), min(3px, 4px)); }',
        'repeated random() arguments evaluated independently': '.a { transform: scale(random(1, 2), random(1, 2)); }',
    },
    reject: {
        'linear-gradient with default to bottom direction': { code: '.a { mask: «linear-gradient(to bottom, red, blue)»; }', messages: /linear-gradient\(\) equals "linear-gradient\(red, blue\)"/v, fixed: '.a { mask: linear-gradient(red, blue); }' },
        'repeating-linear-gradient with 180deg before an interpolation color space': { code: '.a { --sheen: «repeating-linear-gradient(180.0DEG in oklab, red, blue)»; }', fixed: '.a { --sheen: repeating-linear-gradient(in oklab, red, blue); }' },
        'multiline linear-gradient with 0.5turn direction': { code: '.a { mask: «linear-gradient(\n    0.5turn,\n    red,\n    blue\n)»; }', fixed: '.a { mask: linear-gradient(\n    red,\n    blue\n); }' },
        'nested max(min, min(val, max)) equivalent to clamp()': { code: '.a { width: «max(1rem, min(50% - 2px, 20rem))»; }', fixed: '.a { width: clamp(1rem, 50% - 2px, 20rem); }' },
        'cubic-bezier and steps() functions with shorter keyword forms': { code: '.a { transition-timing-function: «cubic-bezier(.25, .1, .25, 1)», «steps(1, start)», «steps(4, jump-end)»; }', fixed: '.a { transition-timing-function: ease, step-start, steps(4); }' },
        'scale() with identical axes and translate() with zero y offset': { code: '.a { transform: «scale(var(--s), var(--s))» «translate(-50%, 0)»; }', fixed: '.a { transform: scale(var(--s)) translate(-50%); }' },
        'default direction containing a comment without autofixing': { code: '.a { mask: «linear-gradient(to bottom /* down */, red, blue)»; }' },
    },
});
