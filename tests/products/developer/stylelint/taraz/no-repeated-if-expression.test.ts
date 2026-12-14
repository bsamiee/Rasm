import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-repeated-if-expression', {
    accept: {
        '2 declarations with same if(media(...)) condition allowed by default': '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 40rem): 4px; else: 12px); }',
        '3 declarations with distinct if() conditions': '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 50rem): 4px; else: 12px); margin: if(media(width < 60rem): 0; else: 8px); }',
        'same if(media(...)) condition across separate rules': '.a { padding: if(media(width < 40rem): 8px; else: 16px); } .b { gap: if(media(width < 40rem): 4px; else: 12px); } .c { margin: if(media(width < 40rem): 0; else: 8px); }',
        'whitespace inside strings distinguishes style() conditions': '.card { padding: if(style(--mode: "a  b"): 8px); gap: if(style(--mode: "a b"): 4px); margin: if(style(--mode: "a   b"): 0); }',
        'fallback declarations for the same property count once': '.card { gap: if(media(width < 40rem): 4px); GAP: if(media(width < 40rem): 2px); gap: if(media(width < 40rem): 6px); }',
        'branches following else cannot evaluate their conditions': '.card { padding: if(else: 8px; media(width < 40rem): 1px); gap: if(else: 4px; media(width < 40rem): 2px); margin: if(else: 0; media(width < 40rem): 3px); }',
        'a style query of the custom property being computed is cyclic': '.card { --tone: if(style(--tone: dark): dark; else: light); color: if(style(--tone: dark): white); outline-color: if(style(--tone: dark): gold); }',
    },
    reject: {
        'escaped and case-varied condition function names share an identity': {
            code: String.raw`.card { «padding: IF(MeDiA(width < 40rem): 8px);» gap: if(m\65 dia(width < 40rem): 4px); margin: \69 f(media(width < 40rem): 0); }`,
            text: 'Repeated if(media(width < 40rem): ...) across 3 properties in one block. Reuse one custom property for the test and retain branch order and fallbacks',
        },
        'whitespace between tokens keeps the same condition': { code: '.card { «padding: if(media(width  <  40rem): 8px);» gap: if(media(width < 40rem): 4px); margin: if(media(width < 40rem): 0); }' },
    },
});

testRule('no-repeated-if-expression', {
    setting: [true, { threshold: 2 }],
    reject: {
        '2 declarations with same if(media(...)) condition flagged at threshold 2': { code: '.card { «padding: if(media(width < 40rem): 8px; else: 16px);» gap: if(media(width < 40rem): 4px; else: 12px); }' },
    },
});
