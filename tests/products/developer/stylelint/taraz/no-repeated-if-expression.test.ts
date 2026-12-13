import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/no-repeated-if-expression';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { threshold: 2 }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { threshold: 1 }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'flags 3 or more declarations repeating the same if() condition in one rule',
    config: true,
    accept: [
        { description: '2 declarations with same if(media(...)) condition allowed by default', code: '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 40rem): 4px; else: 12px); }' },
        { description: '3 declarations with distinct if() conditions', code: '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 50rem): 4px; else: 12px); margin: if(media(width < 60rem): 0; else: 8px); }' },
        { description: 'same if(media(...)) condition across separate rules', code: '.a { padding: if(media(width < 40rem): 8px; else: 16px); } .b { gap: if(media(width < 40rem): 4px; else: 12px); } .c { margin: if(media(width < 40rem): 0; else: 8px); }' },
        { description: 'whitespace inside strings distinguishes style() conditions', code: '.card { padding: if(style(--mode: "a  b"): 8px); gap: if(style(--mode: "a b"): 4px); margin: if(style(--mode: "a   b"): 0); }' },
        {
            description: 'fallback declarations for the same property count once',
            code: '.card { gap: if(media(width < 40rem): 4px); GAP: if(media(width < 40rem): 2px); gap: if(media(width < 40rem): 6px); }',
        },
        {
            description: 'branches following else cannot evaluate their conditions',
            code: '.card { padding: if(else: 8px; media(width < 40rem): 1px); gap: if(else: 4px; media(width < 40rem): 2px); margin: if(else: 0; media(width < 40rem): 3px); }',
        },
        {
            description: 'a style query of the custom property being computed is cyclic',
            code: '.card { --tone: if(style(--tone: dark): dark; else: light); color: if(style(--tone: dark): white); outline-color: if(style(--tone: dark): gold); }',
        },
    ],
    reject: [
        {
            description: 'escaped and case-varied condition function names share an identity',
            code: String.raw`.card { padding: IF(MeDiA(width < 40rem): 8px); gap: if(m\65 dia(width < 40rem): 4px); margin: \69 f(media(width < 40rem): 0); }`,
            message: `Repeated if(media(width < 40rem): ...) across 3 properties in one block. Reuse one custom property for the test and retain branch order and fallbacks (${RULE_NAME})`,
            line: 1,
            column: 9,
        },
        {
            description: 'whitespace between tokens keeps the same condition',
            code: '.card { padding: if(media(width  <  40rem): 8px); gap: if(media(width < 40rem): 4px); margin: if(media(width < 40rem): 0); }',
            message: `Repeated if(media(width < 40rem): ...) across 3 properties in one block. Reuse one custom property for the test and retain branch order and fallbacks (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 50,
        },
        {
            description: '3 declarations with identical if(media(...)) condition in same rule',
            code: '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 40rem): 4px; else: 12px); margin: if(media(width < 40rem): 0; else: 8px); }',
            message: `Repeated if(media(width < 40rem): ...) across 3 properties in one block. Reuse one custom property for the test and retain branch order and fallbacks (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 60,
        },
    ],
});

testRule({
    description: 'supports custom threshold option',
    config: [true, { threshold: 2 }],
    reject: [
        {
            description: '2 declarations with same if(media(...)) condition flagged at threshold 2',
            code: '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 40rem): 4px; else: 12px); }',
            message: `Repeated if(media(width < 40rem): ...) across 2 properties in one block. Reuse one custom property for the test and retain branch order and fallbacks (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 60,
        },
    ],
});
