import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-nested-calc', {
    accept: {
        'sums that already stand alone': ['.a{width: calc(1px + (2px * 3));}', '.a{width: min((var(--terms)), 10px);}', '.a{width: calc(var(--width, calc(3px)));}', '.a{width: calc-size(auto, size + 1px);}'],
    },
    reject: {
        'a substitution keeps its group': { code: '.a{width: min(«calc(var(--terms))», 10px);}', text: 'Unexpected calc() inside min(); math functions take calc sums directly', fixed: '.a{width: min((var(--terms)), 10px);}' },
        'nested wrappers around a comment': {
            code: '.a{width: min(«calc(1px)»/*keep*/, «calc(2px + «calc(3px)»)»);}',
            text: ['Unexpected calc() inside calc(); math functions take calc sums directly', 'Unexpected calc() inside min(); math functions take calc sums directly', 'Unexpected calc() inside min(); math functions take calc sums directly'],
            fixed: '.a{width: min(1px/*keep*/, 2px + (3px));}',
        },
        'a disabled line': {
            code: `.a{width: max(1px, «calc(5px)»,
/* stylelint-disable-next-line taraz/no-nested-calc */
calc(6px));}`,
            text: 'Unexpected calc() inside max(); math functions take calc sums directly',
            fixed: `.a{width: max(1px, 5px,
/* stylelint-disable-next-line taraz/no-nested-calc */
calc(6px));}`,
        },
        'a grouped calc-size() sum': { code: '.a{width: calc-size(auto, («calc(size + 1px)»));}', text: 'Unexpected calc() inside calc-size(); math functions take calc sums directly', fixed: '.a{width: calc-size(auto, (size + 1px));}' },
        'an escaped name in a media query': { code: String.raw`@media (width < max(3px, «ca\6c c(100px)»)) {.a{color: red}}`, text: 'Unexpected calc() inside max(); math functions take calc sums directly', fixed: '@media (width < max(3px, 100px)) {.a{color: red}}' },
    },
});
