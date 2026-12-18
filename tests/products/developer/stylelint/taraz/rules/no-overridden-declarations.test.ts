import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-overridden-declarations', {
    accept: {
        'a longhand after its shorthand': '.a { transition: display 1s; transition-behavior: allow-discrete; animation: spin 1s; animation-timeline: view(); }',
        'a longhand the shorthand leaves alone': '.a { text-wrap-style: balance; white-space: nowrap; }',
        'an important longhand': '.a { transition-behavior: allow-discrete !important; transition: display 1s; }',
        'a shorthand in another block': '.a { transition-behavior: allow-discrete; } .b { transition: display 1s; }',
        'starting values after the final ones': '.a { opacity: 1; @starting-style { opacity: 0; } } .b { opacity: 1; } @starting-style { .b { opacity: 0; } }',
        'a final value that applies under a narrower condition or another layer': '.a { @starting-style { opacity: 0; } @media print { opacity: 1; } } @layer base { @starting-style { .b { opacity: 0; } } } @layer theme { .b { opacity: 1; } }',
    },
    reject: {
        'longhands reset by a later shorthand': {
            code: '.a { «animation-timeline: view();» «transition-behavior: allow-discrete;» animation: spin 1s; transition: display 1s; }',
            text: ['"animation" below resets "animation-timeline". Move "animation-timeline" after it', '"transition" below resets "transition-behavior". Move "transition-behavior" after it'],
        },
        'nested starting values before the final ones': { code: '.a { @starting-style { «opacity: 0;» scale: 0; } opacity: 1; }', text: '"opacity" below overrides "opacity" in this @starting-style. Move @starting-style after it' },
        'starting values before a later rule for the same selector': { code: '@starting-style { .a { «background-color: red;» } } .a { background: blue; }' },
    },
});
