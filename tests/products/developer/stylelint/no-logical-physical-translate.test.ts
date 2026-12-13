import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/no-logical-physical-translate';

// --- [OPERATIONS] ----------------------------------------------------------------------

const rejected = (selector: string, translation: string): string =>
    `Rule "${selector}" pairs logical inline placement with horizontal translation "${translation}", which ignores writing direction; add a :dir() override or a var() sign set under :dir() (${RULE_NAME})`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'flags logical inline positioning paired with unguarded horizontal percentage translation',
    config: true,
    accept: [
        { description: 'vertical percentage translation only', code: '.tip { inset-inline-start: 50%; translate: 0 -50%; }' },
        { description: ':dir()-scoped sign property in transform translateX', code: ':root:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; transform: translateX(calc(var(--dir) * -50%)); }' },
        { description: 'sibling :dir(rtl) override', code: '.tip { inset-inline-start: 50%; translate: -50% 0; } .tip:dir(rtl) { translate: 50% 0; }' },
        { description: 'nested &:dir(rtl) override', code: '.tip { inset-inline-start: 50%; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } }' },
        { description: 'rule scoped directly to :dir(ltr)', code: '.tip:dir(ltr) { inset-inline-start: 50%; translate: -50% 0; }' },
        { description: 'auto inset-inline-start ignored', code: '.tip { inset-inline-start: auto; translate: -50% 0; }' },
        { description: 'zero horizontal percentage translation', code: '.tip { inset-inline-start: 50%; translate: 0% -50%; }' },
    ],
    reject: [
        {
            description: 'inset-inline-start with unguarded horizontal translate',
            code: '.tip { inset-inline-start: 50%; translate: -50% 0; }',
            message: rejected('.tip', '-50%'),
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 48,
        },
        {
            description: 'var() sign expression whose property no :dir() rule sets',
            code: '.tip { inset-inline-start: 50%; translate: calc(-50% * var(--dir, 1)) 0; }',
            message: rejected('.tip', 'calc(-50% * var(--dir, 1))'),
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 70,
        },
        {
            description: 'inset-inline-end with unguarded transform translateX',
            code: '.tip { inset-inline-end: 0; transform: translateX(50%); }',
            message: rejected('.tip', 'translateX(50%)'),
            line: 1,
            column: 40,
            endLine: 1,
            endColumn: 55,
        },
        {
            description: 'inset-inline shorthand with unguarded transform translate3d',
            code: '.tip { inset-inline: 50%; transform: translate3d(-50%, 0, 0); }',
            message: rejected('.tip', 'translate3d(-50%, 0, 0)'),
            line: 1,
            column: 38,
            endLine: 1,
            endColumn: 61,
        },
    ],
});
