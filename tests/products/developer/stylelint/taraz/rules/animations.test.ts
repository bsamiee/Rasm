import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-discrete-starting-style', {
    accept: {
        '@starting-style with allow-discrete transition': '.popover { transition: display 200ms allow-discrete, opacity 200ms; @starting-style { opacity: 0; } }',
        '@starting-style after all reset cancels discrete transition': '.dialog { transition: display 200ms; all: unset; @starting-style { opacity: 0; } }',
    },
    reject: {
        '@starting-style with discrete transition missing allow-discrete': { code: '.dialog { transition: display 200ms, opacity 200ms; «@starting-style { opacity: 0; }» }', messages: /transition of "display" lacks allow-discrete/v },
        '@starting-style ignoring allow-discrete inside a comment': { code: '.dialog { transition: display 200ms; transition-behavior: normal /* allow-discrete */; «@starting-style { opacity: 0; }» }', messages: /transition of "display" lacks allow-discrete/v },
        '@starting-style matching transition-behavior by slot index': { code: '.dialog { transition: opacity 200ms, display 200ms; transition-behavior: allow-discrete, normal; «@starting-style { opacity: 0; }» }', messages: /transition of "display" lacks allow-discrete/v },
    },
});
