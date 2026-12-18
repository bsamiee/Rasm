import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-repeated-if-expression', {
    accept: {
        'two declarations sharing an if(media(...)) condition under default threshold 3': '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 40rem): 4px; else: 12px); }',
        'three declarations with distinct if() conditions': '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 50rem): 4px; else: 12px); margin: if(media(width < 60rem): 0; else: 8px); }',
        'identical if(media(...)) conditions across separate rules': '.a { padding: if(media(width < 40rem): 8px; else: 16px); } .b { gap: if(media(width < 40rem): 4px; else: 12px); } .c { margin: if(media(width < 40rem): 0; else: 8px); }',
        'style() string literals differing in internal whitespace': '.card { padding: if(style(--mode: "a  b"): 8px); gap: if(style(--mode: "a b"): 4px); margin: if(style(--mode: "a   b"): 0); }',
        'repeated fallback declarations for the same property counted once': '.card { gap: if(media(width < 40rem): 4px); GAP: if(media(width < 40rem): 2px); gap: if(media(width < 40rem): 6px); }',
        'unreachable branches placed after else': '.card { padding: if(else: 8px; media(width < 40rem): 1px); gap: if(else: 4px; media(width < 40rem): 2px); margin: if(else: 0; media(width < 40rem): 3px); }',
        'cyclic style() query on the custom property being declared': '.card { --tone: if(style(--tone: dark): dark; else: light); color: if(style(--tone: dark): white); outline-color: if(style(--tone: dark): gold); }',
    },
    reject: {
        'escaped and mixed-case if() and media() names sharing one normalized condition': { code: String.raw`.card { «padding: IF(MeDiA(width < 40rem): 8px);» gap: if(m\65 dia(width < 40rem): 4px); margin: \69 f(media(width < 40rem): 0); }`, messages: /if\(media\(width < 40rem\): \.\.\.\) across 3/v },
        'conditions differing only in token whitespace': { code: '.card { «padding: if(media(width  <  40rem): 8px);» gap: if(media(width < 40rem): 4px); margin: if(media(width < 40rem): 0); }' },
    },
});

testRule('no-repeated-if-expression', { setting: [true, { threshold: 2 }], reject: { 'two declarations sharing an if(media(...)) condition at threshold 2': { code: '.card { «padding: if(media(width < 40rem): 8px; else: 16px);» gap: if(media(width < 40rem): 4px; else: 12px); }' } } });
