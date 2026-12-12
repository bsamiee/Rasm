import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/no-unknown-custom-properties';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { ignoreProperties: ['--runtime', '/^--ext-/'] }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { ignoreProperties: [123] }] }, { config: [true, { ignoreProperties: ['/[unclosed/'] }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'verifies var() and style() references against sheet, @property, @function scope, and ignoreProperties',
    config: [true, { ignoreProperties: ['--viewport-height', '/^--ext-/'] }],
    accept: [
        { description: 'declared in sheet', code: ':root { --ink: black; } .a { color: var(--ink); }' },
        { description: 'declared via @property', code: '@property --tier { syntax: "<integer>"; inherits: false; initial-value: 0; } .a { opacity: if(style(--tier > 0): 1; else: 0); }' },
        { description: 'fallback-guarded var()', code: '.a { aspect-ratio: var(--ratio, 1); }' },
        { description: 'ignored runtime property', code: '.a { block-size: var(--viewport-height); inline-size: var(--ext-w); }' },
        { description: '@function parameter and local variable', code: '@function --double(--n <number>) returns <number> { --factor: 2; result: calc(var(--n) * var(--factor)); }' },
        { description: 'dashed custom-ident value on RHS of style() equality is not a custom property reference', code: ':root { --mode: --compact; } @container style(--mode: --compact) { .a { display: block; } }' },
        { description: '@container inside @function sees function scope parameters', code: '@function --adaptive(--mode) { @container style(--mode: compact) { result: 1; } result: 0; }' },
    ],
    reject: [
        {
            description: 'unknown var()',
            code: '.a { color: var(--missing); }',
            message: `Unexpected unknown custom property "--missing" (${RULE_NAME})`,
            line: 1,
            column: 17,
            endLine: 1,
            endColumn: 26,
        },
        {
            description: 'unknown property inside var() fallback',
            code: '.a { color: var(--opt, var(--missing)); }',
            message: `Unexpected unknown custom property "--missing" (${RULE_NAME})`,
            line: 1,
            column: 28,
            endLine: 1,
            endColumn: 37,
        },
        {
            description: 'unknown property in if(style(...))',
            code: '.a { color: if(style(--unknown-flag: 1): red; else: blue); }',
            message: `Unexpected unknown custom property "--unknown-flag" (${RULE_NAME})`,
            line: 1,
            column: 22,
            endLine: 1,
            endColumn: 36,
        },
        {
            description: 'unknown property in @container style(...)',
            code: '@container style(--unknown-mode: compact) { .a { display: block; } }',
            message: `Unexpected unknown custom property "--unknown-mode" (${RULE_NAME})`,
            line: 1,
            column: 18,
            endLine: 1,
            endColumn: 32,
        },
        {
            description: 'unknown var() inside math function in style() range query',
            code: '.a { opacity: if(style(abs(var(--missing-a)) > var(--missing-b)): 1; else: 0); }',
            warnings: [
                {
                    message: `Unexpected unknown custom property "--missing-a" (${RULE_NAME})`,
                    line: 1,
                    column: 32,
                    endLine: 1,
                    endColumn: 43,
                },
                {
                    message: `Unexpected unknown custom property "--missing-b" (${RULE_NAME})`,
                    line: 1,
                    column: 52,
                    endLine: 1,
                    endColumn: 63,
                },
            ],
        },
        {
            description: '@function local variable does not leak to sibling rules',
            code: '@function --f(--n <number>) { --local: 1; result: var(--n); } .a { z-index: var(--local); }',
            message: `Unexpected unknown custom property "--local" (${RULE_NAME})`,
            line: 1,
            column: 81,
            endLine: 1,
            endColumn: 88,
        },
    ],
});
