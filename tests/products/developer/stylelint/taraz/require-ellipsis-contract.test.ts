import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/require-ellipsis-contract';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'requires overflow clipping and nowrap or line-clamp for text-overflow: ellipsis',
    config: true,
    accept: [
        { description: 'overflow hidden with local white-space nowrap', code: '.label { overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }' },
        { description: 'overflow hidden with parent rule white-space nowrap', code: '.list { white-space: nowrap; .label { overflow: hidden; text-overflow: ellipsis; } }' },
        { description: 'overflow-inline clip with text-wrap nowrap', code: '.label { overflow-inline: clip; text-wrap: nowrap; text-overflow: ellipsis; }' },
        { description: 'overflow hidden with -webkit-line-clamp', code: '.label { overflow: hidden; -webkit-line-clamp: 2; text-overflow: ellipsis; }' },
        { description: 'text-overflow clip does not require ellipsis contract', code: '.label { text-overflow: clip; }' },
    ],
    reject: [
        {
            description: 'bare text-overflow: ellipsis missing overflow and wrap contract',
            code: '.label { text-overflow: ellipsis; }',
            message: `"text-overflow: ellipsis" requires overflow/overflow-inline (hidden or clip) and white-space/text-wrap nowrap or line-clamp to truncate text (${RULE_NAME})`,
            line: 1,
            column: 10,
            endLine: 1,
            endColumn: 34,
        },
        {
            description: 'missing overflow when only white-space nowrap is present',
            code: '.label { white-space: nowrap; text-overflow: ellipsis; }',
            message: `"text-overflow: ellipsis" requires overflow/overflow-inline (hidden or clip) to truncate text (${RULE_NAME})`,
            line: 1,
            column: 31,
            endLine: 1,
            endColumn: 55,
        },
        {
            description: 'missing nowrap when only overflow hidden is present',
            code: '.label { overflow: hidden; text-overflow: ellipsis; }',
            message: `"text-overflow: ellipsis" requires white-space/text-wrap nowrap or line-clamp to truncate text (${RULE_NAME})`,
            line: 1,
            column: 28,
            endLine: 1,
            endColumn: 52,
        },
        {
            description: 'parent overflow hidden does not satisfy local overflow requirement',
            code: '.list { overflow: hidden; .label { white-space: nowrap; text-overflow: ellipsis; } }',
            message: `"text-overflow: ellipsis" requires overflow/overflow-inline (hidden or clip) to truncate text (${RULE_NAME})`,
            line: 1,
            column: 57,
            endLine: 1,
            endColumn: 81,
        },
    ],
});
