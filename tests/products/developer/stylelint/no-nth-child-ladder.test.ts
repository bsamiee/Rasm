import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/no-nth-child-ladder';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { minRun: 4, includeNthOfType: true }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { minRun: 1 }] }, { config: [true, { unknown: true }] }],
});

testRule({
    description: 'flags indexed :nth-child ladders reducible to Chrome 158 sibling-index()',
    config: true,
    accept: [
        { description: 'fewer than 3 siblings', code: '.item:nth-child(1) { transition-delay: 0ms; } .item:nth-child(2) { transition-delay: 50ms; }' },
        { description: 'periodic An+B parity selectors', code: '.row:nth-child(odd) { opacity: 0.9; } .row:nth-child(even) { opacity: 1; } .row:nth-child(3n+1) { opacity: 0.8; }' },
        { description: 'filtered :nth-child(k of S) not equivalent to sibling-index()', code: '.item:nth-child(1 of .active) { order: 1; } .item:nth-child(2 of .active) { order: 2; } .item:nth-child(3 of .active) { order: 3; }' },
        { description: 'non-numeric keyword values', code: '.slot:nth-child(1) { grid-area: header; } .slot:nth-child(2) { grid-area: main; } .slot:nth-child(3) { grid-area: footer; }' },
    ],
    reject: [
        {
            description: '3-rule transition-delay stagger ladder',
            code: '.item:nth-child(1) { transition-delay: 0ms; } .item:nth-child(2) { transition-delay: 50ms; } .item:nth-child(3) { transition-delay: 100ms; }',
            message: `Found 3 indexed :nth-* rules assigning "transition-delay" on ".item:nth-child(*)"; collapse into one algebraic rule with sibling-index() (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 46,
        },
        {
            description: 'handles selectors containing ::before pseudo-elements cleanly',
            code: '.item:nth-child(1)::before { opacity: 0.2; } .item:nth-child(2)::before { opacity: 0.5; } .item:nth-child(3)::before { opacity: 0.9; }',
            message: `Found 3 indexed :nth-* rules assigning "opacity" on ".item:nth-child(*)::before"; collapse into one algebraic rule with sibling-index() (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 45,
        },
    ],
});

testRule({
    description: 'supports includeNthOfType option',
    config: [true, { includeNthOfType: true }],
    reject: [
        {
            description: ':nth-of-type ladder when enabled',
            code: 'li:nth-of-type(1) { z-index: 1; } li:nth-of-type(2) { z-index: 2; } li:nth-of-type(3) { z-index: 3; }',
            message: `Found 3 indexed :nth-* rules assigning "z-index" on "li:nth-of-type(*)"; collapse into one algebraic rule with sibling-index() (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 34,
        },
    ],
});
