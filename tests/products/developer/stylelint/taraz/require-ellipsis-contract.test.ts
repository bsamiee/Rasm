import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/require-ellipsis-contract';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });

testRule({
    description: 'requires a non-visible overflow value for text-overflow: ellipsis',
    config: true,
    accept: [
        { description: 'overflow hidden with local white-space nowrap', code: '.label { overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }' },
        { description: 'overflow hidden with parent rule white-space nowrap', code: '.list { white-space: nowrap; .label { overflow: hidden; text-overflow: ellipsis; } }' },
        { description: 'overflow-inline clip with text-wrap nowrap', code: '.label { overflow-inline: clip; text-wrap: nowrap; text-overflow: ellipsis; }' },
        { description: 'overflow hidden with -webkit-line-clamp', code: '.label { overflow: hidden; -webkit-line-clamp: 2; text-overflow: ellipsis; }' },
        { description: 'long words can overflow a wrapped line', code: '.label { overflow: hidden; text-overflow: ellipsis; }' },
        { description: 'ellipsis can also indicate horizontally scrollable overflow', code: '.label { overflow: auto; text-overflow: ellipsis; }' },
        { description: 'the overflow-inline policy can be a token', code: '.label { overflow-inline: var(--overflow); text-overflow: ellipsis; }' },
        { description: 'scrollable block overflow computes visible inline overflow to auto', code: '.label { overflow-inline: visible; overflow-block: hidden; text-overflow: ellipsis; }' },
        { description: 'vertical writing uses the second shorthand value', code: '.label { writing-mode: vertical-rl; overflow: visible clip; text-overflow: ellipsis; }' },
        { description: 'inherited writing mode can set the inline axis', code: '.vertical { writing-mode: vertical-rl; .label { overflow: visible clip; text-overflow: ellipsis; } }' },
        { description: 'an important logical longhand wins over a physical reset', code: '.label { overflow-inline: clip !important; overflow-x: visible; text-overflow: ellipsis; }' },
        { description: 'a stylesheet can set overflow in another rule for the same selector', code: '.label { overflow: clip; } @media print { .label { text-overflow: ellipsis; } }' },
        { description: 'a substitution can replace both shorthand components', code: '.label { overflow: visible var(--block); text-overflow: ellipsis; }' },
        { description: 'revert-layer can obtain non-visible overflow from a different layer', code: '.label { overflow: revert-layer; text-overflow: ellipsis; }' },
        { description: 'a later text-overflow value replaces ellipsis', code: '.label { text-overflow: ellipsis; text-overflow: clip; }' },
        { description: 'a later all reset also clears ellipsis', code: '.label { text-overflow: ellipsis; all: unset; }' },
        { description: 'a keyframe uses overflow from its animated element', code: '@keyframes truncate { to { text-overflow: ellipsis; } } .label { overflow: hidden; animation: truncate 1s; }' },
        { description: 'text-overflow clip does not require ellipsis contract', code: '.label { text-overflow: clip; }' },
    ],
    reject: [
        {
            description: 'separate blocks with the same media test share the cascade',
            code: '@media (width >= 40rem) { .label { overflow: clip; } }\n@media (width >= 40rem) { .label { overflow: visible;\ntext-overflow: ellipsis; } }',
            message: `Set non-visible inline overflow to make "text-overflow: ellipsis" take effect (${RULE_NAME})`,
            line: 3,
            column: 1,
            endLine: 3,
            endColumn: 25,
        },
        {
            description: 'bare text-overflow: ellipsis missing an overflow declaration',
            code: '.label { text-overflow: ellipsis; }',
            message: `Set non-visible inline overflow to make "text-overflow: ellipsis" take effect (${RULE_NAME})`,
            line: 1,
            column: 10,
            endLine: 1,
            endColumn: 34,
        },
        {
            description: 'missing overflow when only white-space nowrap is present',
            code: '.label { white-space: nowrap; text-overflow: ellipsis; }',
            message: `Set non-visible inline overflow to make "text-overflow: ellipsis" take effect (${RULE_NAME})`,
            line: 1,
            column: 31,
            endLine: 1,
            endColumn: 55,
        },
        {
            description: 'parent overflow hidden does not satisfy local overflow requirement',
            code: '.list { overflow: hidden; .label { white-space: nowrap; text-overflow: ellipsis; } }',
            message: `Set non-visible inline overflow to make "text-overflow: ellipsis" take effect (${RULE_NAME})`,
            line: 1,
            column: 57,
            endLine: 1,
            endColumn: 81,
        },
        ...[
            { description: 'clip on the block axis leaves the horizontal inline axis visible', declarations: 'overflow: visible clip;' },
            { description: 'vertical writing mode can leave overflow-y visible', declarations: 'writing-mode: vertical-lr; overflow: clip visible;' },
            { description: 'logical longhands participate in the shorthand cascade', declarations: 'overflow: clip; overflow-inline: visible;' },
            { description: 'physical and logical longhands share computed values', declarations: 'writing-mode: horizontal-tb; overflow-inline: clip; overflow-x: visible;' },
            { description: 'sideways writing uses the vertical inline axis', declarations: 'writing-mode: sideways-lr; overflow-x: clip;' },
            { description: 'important overflow wins over a later shorthand', declarations: 'overflow-inline: visible !important; overflow: clip;' },
            { description: 'a later rule for the same selector can clear overflow', declarations: '} .label { overflow: hidden; } .label { overflow-inline: visible; overflow-block: clip;' },
        ].map(({ description, declarations }) => ({
            description,
            code: `.label {\ntext-overflow: ellipsis;\n${declarations}\n}`,
            message: `Set non-visible inline overflow to make "text-overflow: ellipsis" take effect (${RULE_NAME})`,
            line: 2,
            column: 1,
            endLine: 2,
            endColumn: 25,
        })),
        {
            description: 'an all reset clears earlier overflow',
            code: '.label { overflow: hidden; all: unset;\ntext-overflow: ellipsis; }',
            message: `Set non-visible inline overflow to make "text-overflow: ellipsis" take effect (${RULE_NAME})`,
            line: 2,
            column: 1,
            endLine: 2,
            endColumn: 25,
        },
    ],
});
