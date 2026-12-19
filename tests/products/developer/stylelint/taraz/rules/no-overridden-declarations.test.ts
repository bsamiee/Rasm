import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-overridden-declarations', {
    accept: {
        'longhand placed after its shorthand': '.a { transition: display 1s; transition-behavior: allow-discrete; animation: spin 1s; animation-timeline: view(); }',
        'longhand untouched by an unrelated shorthand': '.a { text-wrap-style: balance; white-space: nowrap; }',
        'important longhand before a normal shorthand': '.a { transition-behavior: allow-discrete !important; transition: display 1s; }',
        'shorthand in a separate rule': '.a { transition-behavior: allow-discrete; } .b { transition: display 1s; }',
        'nested @starting-style after the final declaration': '.a { opacity: 1; @starting-style { opacity: 0; } }',
        'top-level @starting-style after the rule it starts': '.a { opacity: 1; } @starting-style { .a { opacity: 0; } }',
        'final declaration in a narrower media query': '.a { @starting-style { opacity: 0; } @media print { opacity: 1; } }',
        'final declaration in another layer': '@layer base { @starting-style { .a { opacity: 0; } } } @layer theme { .a { opacity: 1; } }',
    },
    reject: {
        'longhands reset by later animation and transition shorthands': { code: '.a { «animation-timeline: view();» «transition-behavior: allow-discrete;» animation: spin 1s; transition: display 1s; }', messages: [/"animation" below resets "animation-timeline"/v, /"transition" below resets "transition-behavior"/v] },
        'all resets a normal starting value and preserves important and exempt declarations': { code: '.a { @starting-style { «opacity: 0;» scale: 0 !important; direction: rtl; unicode-bidi: isolate; --origin: 3; } all: unset; }', messages: /"all" below overrides "opacity" in this @starting-style/v },
        'top-level @starting-style overridden by a later shorthand rule for the same selector': { code: '@starting-style { .a { «background-color: red;» } } .a { background: blue; }', messages: /"background" below overrides "background-color" in this @starting-style/v },
    },
});
