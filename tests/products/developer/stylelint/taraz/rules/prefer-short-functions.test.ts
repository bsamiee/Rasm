import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-short-functions', {
    accept: {
        'arguments that state another value': '.a { background: linear-gradient(to top, red, blue), radial-gradient(red, blue); transform: scale(1, 2) translate(0, 1px); transition-timing-function: steps(1, jump-none), cubic-bezier(0.2, 0, 0, 1); }',
        'min() outside max() returns its limit when the limits cross': '.a { width: min(10px, max(20px, 5vw)); }',
        'max() with another floor or an unresolved list': '.a { width: max(1px, 2px, min(3px, 4px)); height: max(var(--floor), min(3px, 4px)); }',
        'random() picks a value for each argument': '.a { transform: scale(random(1, 2), random(1, 2)); }',
    },
    reject: {
        'a gradient to the bottom': { code: '.a { mask: «linear-gradient(to bottom, red, blue)»; }', text: 'This linear-gradient() equals "linear-gradient(red, blue)"', fixed: '.a { mask: linear-gradient(red, blue); }' },
        'a direction before an interpolation space': { code: '.a { --sheen: «repeating-linear-gradient(180.0DEG in oklab, red, blue)»; }', fixed: '.a { --sheen: repeating-linear-gradient(in oklab, red, blue); }' },
        'line breaks between arguments': { code: '.a { mask: «linear-gradient(\n    0.5turn,\n    red,\n    blue\n)»; }', fixed: '.a { mask: linear-gradient(\n    red,\n    blue\n); }' },
        'a value held between limits': { code: '.a { width: «max(1rem, min(50% - 2px, 20rem))»; }', fixed: '.a { width: clamp(1rem, 50% - 2px, 20rem); }' },
        'named easing': { code: '.a { transition-timing-function: «cubic-bezier(.25, .1, .25, 1)», «steps(1, start)», «steps(4, jump-end)»; }', fixed: '.a { transition-timing-function: ease, step-start, steps(4); }' },
        'one argument for both axes': { code: '.a { transform: «scale(var(--s), var(--s))» «translate(-50%, 0)»; }', fixed: '.a { transform: scale(var(--s)) translate(-50%); }' },
        'a comment in the removed text': { code: '.a { mask: «linear-gradient(to bottom /* down */, red, blue)»; }' },
    },
});
