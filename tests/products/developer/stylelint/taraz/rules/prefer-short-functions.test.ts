import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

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
