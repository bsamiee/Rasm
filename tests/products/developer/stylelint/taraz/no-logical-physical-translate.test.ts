import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/no-logical-physical-translate';

// --- [OPERATIONS] ----------------------------------------------------------------------

const rejected = (selector: string, translation: string): string => `Rule "${selector}" pairs logical inline placement with horizontal translation "${translation}", which ignores writing direction; add a :dir() override or a var() sign set under :dir() (${RULE_NAME})`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });

testRule({
    description: 'flags logical inline positioning paired with unguarded horizontal percentage translation',
    config: true,
    accept: [
        { description: 'equivalent percentages cancel in a horizontal translation', code: '.tip { inset-inline-start: 50%; translate: calc(50% - 50%) 0; }' },
        { description: 'equivalent absolute lengths cancel in inline-side positioning', code: '.tip[data-side=inline-end] { transform: translateX(calc(1in - 96px)); }' },
        { description: 'vertical percentage translation only', code: '.tip { inset-inline-start: 50%; translate: 0 -50%; }' },
        { description: ':dir()-scoped sign property in transform translateX', code: ':root:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; transform: translateX(calc(var(--dir) * -50%)); }' },
        { description: 'sibling :dir(rtl) override', code: '.tip { inset-inline-start: 50%; translate: -50% 0; } .tip:dir(rtl) { translate: 50% 0; }' },
        { description: 'escaped direction pseudo in the same selector', code: String.raw`.tip { inset-inline-start: 50%; translate: -50% 0; &:\64 ir(rtl) { translate: 50% 0; } }` },
        { description: 'direction override under the same media range', code: '@media (width < 700px) { .tip { inset-inline-start: 50%; translate: -50% 0; } } @media (width < 700px) { .tip:dir(rtl) { translate: 50% 0; } }' },
        { description: 'nested &:dir(rtl) override', code: '.tip { inset-inline-start: 50%; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } }' },
        { description: 'nested &:dir(rtl) preserves the subject of a complex selector', code: '.list { & .tip { inset-inline-start: 50%; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } } }' },
        { description: 'rule scoped directly to :dir(ltr)', code: '.tip:dir(ltr) { inset-inline-start: 50%; translate: -50% 0; }' },
        { description: 'auto inset-inline-start ignored', code: '.tip { inset-inline-start: auto; translate: -50% 0; }' },
        { description: 'zero horizontal percentage translation', code: '.tip { inset-inline-start: 50%; translate: 0% -50%; }' },
        { description: 'only vertical motion in conditional translations', code: '.tip { inset-inline-start: 50%; translate: if(media(width > 500px): 0 50%; else: 0 -50%); }' },
        { description: 'a local directional property replaces a local default', code: '.tip { --dir: 1; inset-inline-start: 50%; translate: calc(var(--dir) * -50%) 0; &:dir(rtl) { --dir: -1; } }' },
        { description: 'an explicit inherited value keeps the directional token', code: ':root:dir(rtl) { --dir: -1; } .tip { --dir: inherit; inset-inline-start: 50%; translate: calc(var(--dir) * -50%) 0; }' },
    ],
    reject: [
        {
            description: 'a responsive override leaves the rest of the media range unguarded',
            code: '.tip { inset-inline-start: 50%; translate: -50% 0; } @media (width < 700px) { .tip:dir(rtl) { translate: 50% 0; } }',
            message: rejected('.tip', '-50%'),
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 48,
        },
        {
            description: 'a custom property on an unrelated subject is not an inherited sign',
            code: '.other:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; translate: calc(var(--dir, 1) * -50%) 0; }',
            message: rejected('.tip', 'calc(var(--dir, 1) * -50%)'),
            line: 1,
            column: 75,
            endLine: 1,
            endColumn: 101,
        },
        ...[
            { description: 'a local number shadows the inherited directional token', global: ':root:dir(rtl) { --dir: -1; }', local: '--dir: 1;', variant: '' },
            { description: 'a local calculated number shadows the inherited directional token', global: ':root:dir(rtl) { --dir: -1; }', local: '--dir: calc(2 - 1);', variant: '' },
            { description: 'a normal direction override cannot replace an important local sign', global: '', local: '--dir: 1 !important;', variant: '&:dir(rtl) { --dir: -1; }' },
        ].map(({ description, global, local, variant }) => ({
            description,
            code: `${global} .tip { ${local} inset-inline-start: 50%;\ntranslate: calc(var(--dir) * -50%) 0; ${variant} }`,
            message: rejected('.tip', 'calc(var(--dir) * -50%)'),
            line: 2,
            column: 12,
            endLine: 2,
            endColumn: 35,
        })),
        {
            description: 'an override through an extra selector cannot cover the base rule',
            code: '.tip { inset-inline-start: 50%; translate: -50% 0; &:hover:dir(rtl) { translate: 50% 0; } }',
            message: rejected('.tip', '-50%'),
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 48,
        },
        {
            description: 'the important base declaration defeats a normal direction override',
            code: '.tip { inset-inline-start: 50%; translate: -50% 0 !important; &:dir(rtl) { translate: 50% 0; } }',
            message: rejected('.tip', '-50%'),
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 48,
        },
        {
            description: 'a transform override cannot change the independent translate property',
            code: '.tip { inset-inline-start: 50%; translate: -50% 0; } .tip:dir(rtl) { transform: rotate(30deg); }',
            message: rejected('.tip', '-50%'),
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 48,
        },
        {
            description: 'a descendant direction test cannot establish the subject direction',
            code: '.tip:has(.item:dir(rtl)) { inset-inline-start: 50%; translate: -50% 0; }',
            message: rejected('.tip:has(.item:dir(rtl))', '-50%'),
            line: 1,
            column: 64,
            endLine: 1,
            endColumn: 68,
        },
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
