import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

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
