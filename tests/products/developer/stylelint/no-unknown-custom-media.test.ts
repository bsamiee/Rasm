import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/no-unknown-custom-media';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { ignoreCustomMedia: ['--legacy-mq', '/^--ext-/'] }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { ignoreCustomMedia: [42] }] }, { config: [true, { ignoreCustomMedia: ['/[unclosed/'] }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'checks @media and inline Chrome 158 if(media(--x)) against @custom-media declarations',
    config: [true, { ignoreCustomMedia: ['--external'] }],
    accept: [
        { description: 'declared @custom-media in @media', code: '@custom-media --wide (width >= 48rem); @media (--wide) { .a { display: grid; } }' },
        { description: 'declared boolean @custom-media in if(media())', code: '@custom-media --flag true; .a { display: if(media(--flag): grid; else: block); }' },
        { description: 'standard media features', code: '@media (prefers-reduced-motion: reduce) { .a { animation: none; } }' },
        { description: 'ignored custom media', code: '@media (--external) { .a { display: block; } }' },
    ],
    reject: [
        {
            description: 'unknown @media custom query',
            code: '@media (--missing-mq) { .a { display: grid; } }',
            message: `Unexpected unknown custom media query "--missing-mq" (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 21,
        },
        {
            description: 'unknown inline if(media(--x))',
            code: '.a { display: if(media(--missing-inline): grid; else: block); }',
            message: `Unexpected unknown custom media query "--missing-inline" (${RULE_NAME})`,
            line: 1,
            column: 24,
            endLine: 1,
            endColumn: 40,
        },
        {
            description: 'unknown custom media inside compound query with negation',
            code: '@media screen and (--missing-a) and (not (--missing-b)) { .a { display: grid; } }',
            warnings: [
                {
                    message: `Unexpected unknown custom media query "--missing-a" (${RULE_NAME})`,
                    line: 1,
                    column: 20,
                    endLine: 1,
                    endColumn: 31,
                },
                {
                    message: `Unexpected unknown custom media query "--missing-b" (${RULE_NAME})`,
                    line: 1,
                    column: 43,
                    endLine: 1,
                    endColumn: 54,
                },
            ],
        },
    ],
});
