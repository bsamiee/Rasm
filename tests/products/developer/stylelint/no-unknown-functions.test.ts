import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/no-unknown-functions';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { ignoreFunctions: ['--external', '/^--theme-/'] }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { ignoreFunctions: [true] }] }, { config: [true, { ignoreFunctions: ['/[unclosed/'] }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'validates dashed custom function existence and argument arity',
    config: [true, { ignoreFunctions: ['--ignored'] }],
    accept: [
        { description: '0-argument function', code: '@function --flat() { result: 1; } .a { z-index: --flat(); }' },
        { description: 'optional default parameter omitted or provided', code: '@function --pad(--a <length>, --b <length>: 0px) { result: calc(var(--a) + var(--b)); } .a { padding: --pad(4px); margin: --pad(4px, 8px); }' },
        { description: 'curly-braced comma list counts as one argument', code: '@function --pick(--list) { result: var(--list); } .a { padding: --pick({ 1px, 2px }); }' },
        { description: 'ignored function', code: '.a { padding: --ignored(1px); }' },
        { description: 'regular var() is not mistaken for a dashed function call', code: '.a { color: var(--ink); }' },
    ],
    reject: [
        {
            description: 'unknown dashed function',
            code: '.a { padding: --missing(4px); }',
            message: `Unexpected unknown custom function "--missing()" (${RULE_NAME})`,
            line: 1,
            column: 15,
            endLine: 1,
            endColumn: 29,
        },
        {
            description: 'missing required argument',
            code: '@function --step(--n <number>) { result: var(--n); } .a { z-index: --step(); }',
            message: `Custom function "--step()" expects 1 argument(s), received 0 (${RULE_NAME})`,
            line: 1,
            column: 68,
            endLine: 1,
            endColumn: 76,
        },
        {
            description: 'too many arguments with default range',
            code: '@function --pad(--a <length>, --b <length>: 0px) { result: var(--a); } .a { padding: --pad(1px, 2px, 3px); }',
            message: `Custom function "--pad()" expects 1..2 argument(s), received 3 (${RULE_NAME})`,
            line: 1,
            column: 86,
            endLine: 1,
            endColumn: 106,
        },
        {
            description: 'malformed arguments with mixed curly block',
            code: '@function --step(--n) { result: var(--n); } .a { padding: --step(1px { 2px }); }',
            message: `Custom function "--step()" has malformed arguments (${RULE_NAME})`,
            line: 1,
            column: 59,
            endLine: 1,
            endColumn: 78,
        },
    ],
});
