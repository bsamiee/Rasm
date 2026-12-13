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
    ],
    reject: [
        {
            description: 'whitespace between tokens keeps the same condition',
            code: '.card { padding: if(media(width  <  40rem): 8px); gap: if(media(width < 40rem): 4px); margin: if(media(width < 40rem): 0); }',
            message: `Repeated if(media(width < 40rem): ...) across 3 declarations in the same rule; consolidate into a single @media block or toggled custom property (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 50,
        },
        {
            description: '3 declarations with identical if(media(...)) condition in same rule',
            code: '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 40rem): 4px; else: 12px); margin: if(media(width < 40rem): 0; else: 8px); }',
            message: `Repeated if(media(width < 40rem): ...) across 3 declarations in the same rule; consolidate into a single @media block or toggled custom property (${RULE_NAME})`,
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
            message: `Repeated if(media(width < 40rem): ...) across 2 declarations in the same rule; consolidate into a single @media block or toggled custom property (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 60,
        },
    ],
});
