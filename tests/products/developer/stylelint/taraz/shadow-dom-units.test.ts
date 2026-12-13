import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/shadow-dom-units';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: { '/^(font|font-size|line-height)$/i': ['px'] } }, { config: [{ '/^(font|font-size)$/i': ['px'] }, { severity: 'warning' }] }, { config: [{ '/^(font|font-size)$/i': ['px'] }, { isolated: { '/.*/': ['rem', 'rlh'] }, mode: 'merge', ignoreProperties: ['--root-size'] }] }],
    reject: [{ config: false }, { config: [{ '/[unclosed/': ['px'] }] }, { config: [{ '/.*/': ['px'] }, 'bad'] }, { config: [{ '/.*/': ['px'] }, { mode: 'invalid' }] }, { config: [{ '/.*/': ['px'] }, { ignoreProperties: ['/[unclosed/'] }] }, { config: [{ '/.*/': ['px'] }, { extra: true }] }],
});

testRule({
    description: 'switches unit policy on Shadow DOM selectors and checks @media/@container preludes',
    config: [{ '/^(font|font-size|line-height)$/i': ['px'] }, { ignoreProperties: ['--host-gap'] }],
    accept: [
        { description: 'rem font-size in Light DOM', code: '@layer components { .title { font-size: 1rem; } }' },
        { description: 'rem and rlh inside ::part Light DOM selector', code: 'x-card::part(title) { font-size: 1rem; line-height: 1.5rlh; }' },
        { description: 'px and em inside :host Shadow DOM', code: '@layer components { :host { font-size: 14px; padding: 0.5em; } }' },
        { description: 'ignored custom property in Shadow DOM', code: ':host { --host-gap: 1rem; }' },
    ],
    reject: [
        {
            description: 'px font-size in Light DOM',
            code: '.title { font-size: 16px; }',
            message: `Unexpected unit "px" for property "font-size" (${RULE_NAME})`,
            line: 1,
            column: 21,
            endLine: 1,
            endColumn: 25,
        },
        {
            description: 'cap and ideograph metrics still depend on the root',
            code: ':host { padding: 1rcap; gap: 2ric; margin: 3rch 4rex; }',
            warnings: [
                { message: `Unexpected unit "rcap" for property "padding" (${RULE_NAME})`, line: 1, column: 18, endLine: 1, endColumn: 23 },
                { message: `Unexpected unit "ric" for property "gap" (${RULE_NAME})`, line: 1, column: 30, endLine: 1, endColumn: 34 },
                { message: `Unexpected unit "rch" for property "margin" (${RULE_NAME})`, line: 1, column: 44, endLine: 1, endColumn: 48 },
                { message: `Unexpected unit "rex" for property "margin" (${RULE_NAME})`, line: 1, column: 49, endLine: 1, endColumn: 53 },
            ],
        },
        {
            description: 'rem inside :host Shadow DOM',
            code: ':host { padding: 1rem; }',
            message: `Unexpected unit "rem" for property "padding" (${RULE_NAME})`,
            line: 1,
            column: 18,
            endLine: 1,
            endColumn: 22,
        },
        {
            description: 'rlh inside ::slotted Shadow DOM',
            code: '::slotted(p) { line-height: 1.5rlh; }',
            message: `Unexpected unit "rlh" for property "line-height" (${RULE_NAME})`,
            line: 1,
            column: 29,
            endLine: 1,
            endColumn: 35,
        },
        {
            description: 'rem in @media query inside Shadow DOM sheet',
            code: ':host { display: block; } @media (width >= 40rem) { .box { padding: 8px; } }',
            message: `Unexpected unit "rem" in @media inside Shadow DOM stylesheet (${RULE_NAME})`,
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 49,
        },
    ],
});

testRule({
    description: 'supports merge mode combining document and isolated policies',
    config: [{ '/^font-size$/i': ['px'] }, { isolated: { '/.*/': ['rem'] }, mode: 'merge' }],
    reject: [
        {
            description: 'both px on font-size and rem rejected in merge mode',
            code: ':host { font-size: 14px; padding: 1rem; }',
            warnings: [
                {
                    message: `Unexpected unit "px" for property "font-size" (${RULE_NAME})`,
                    line: 1,
                    column: 20,
                    endLine: 1,
                    endColumn: 24,
                },
                {
                    message: `Unexpected unit "rem" for property "padding" (${RULE_NAME})`,
                    line: 1,
                    column: 35,
                    endLine: 1,
                    endColumn: 39,
                },
            ],
        },
    ],
});
