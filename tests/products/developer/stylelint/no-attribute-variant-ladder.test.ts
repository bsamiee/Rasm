import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/no-attribute-variant-ladder';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { minVariants: 4, minSharedProperties: 3, minSimilarity: 0.9, tokenLayers: ['tokens'] }] }],
    reject: [{ config: false }, { config: [true, 42] }, { config: [true, { minSimilarity: 2 }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'flags repeated standard-property variant ladders while exempting custom-property hook maps',
    config: true,
    accept: [
        {
            description: 'custom-property-only hook map (idiomatic parameterized pattern)',
            code: '.badge[data-tone="info"] { --tone: var(--info); } .badge[data-tone="warn"] { --tone: var(--warn); } .badge[data-tone="danger"] { --tone: var(--danger); }',
        },
        {
            description: 'interactive state selectors exempt',
            code: '.btn[data-tone="info"]:hover { color: a; background: b; } .btn[data-tone="warn"]:hover { color: c; background: d; } .btn[data-tone="danger"]:hover { color: e; background: f; }',
        },
        {
            description: 'diverging layout display modes exempt',
            code: '.view[data-mode="grid"] { display: grid; gap: 1rem; } .view[data-mode="list"] { display: flex; gap: 1rem; } .view[data-mode="hidden"] { display: none; gap: 0; }',
        },
        {
            description: 'fewer than 3 variants',
            code: '.badge[data-tone="info"] { color: var(--a); background: var(--b); } .badge[data-tone="warn"] { color: var(--c); background: var(--d); }',
        },
    ],
    reject: [
        {
            description: '3 attribute variants duplicating standard CSS properties',
            code: '.badge[data-tone="info"] { background: var(--a); color: var(--b); } .badge[data-tone="warn"] { background: var(--c); color: var(--d); } .badge[data-tone="danger"] { background: var(--e); color: var(--f); }',
            message: `Found 3 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties; parameterize with custom-property hooks, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 68,
        },
        {
            description: '3 BEM modifier variants duplicating standard CSS properties',
            code: '.btn--sm { padding: 4px; font-size: 12px; } .btn--md { padding: 8px; font-size: 14px; } .btn--lg { padding: 12px; font-size: 16px; }',
            message: `Found 3 variant rules on ".btn--*" duplicating standard CSS properties; parameterize with custom-property hooks, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 44,
        },
        {
            description: 'detects 3-variant cluster even when the first rule in the family is an outlier',
            code: '.badge[data-tone="reset"] { font-size: 1rem; line-height: 1.5; } .badge[data-tone="info"] { background: var(--a); color: var(--b); } .badge[data-tone="warn"] { background: var(--c); color: var(--d); } .badge[data-tone="danger"] { background: var(--e); color: var(--f); }',
            message: `Found 3 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties; parameterize with custom-property hooks, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 66,
            endLine: 1,
            endColumn: 133,
        },
        {
            description: 'canonicalizes prefix-overlapping BEM class selectors without string corruption',
            code: '.btn--a.btn--ab { padding: 4px; font-size: 12px; } .btn--b.btn--ab { padding: 8px; font-size: 14px; } .btn--c.btn--ab { padding: 12px; font-size: 16px; }',
            message: `Found 3 variant rules on ".btn--*.btn--ab" duplicating standard CSS properties; parameterize with custom-property hooks, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 51,
        },
    ],
});
