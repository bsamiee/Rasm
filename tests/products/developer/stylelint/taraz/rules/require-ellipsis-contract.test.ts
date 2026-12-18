import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('require-ellipsis-contract', {
    accept: {
        'overflow-inline clip with text-wrap nowrap': '.label { overflow-inline: clip; text-wrap: nowrap; text-overflow: ellipsis; }',
        'long words can overflow a wrapped line': '.label { overflow: hidden; text-overflow: ellipsis; }',
        'ellipsis can also indicate horizontally scrollable overflow': '.label { overflow: auto; text-overflow: ellipsis; }',
        'the overflow-inline policy can be a token': '.label { overflow-inline: var(--overflow); text-overflow: ellipsis; }',
        'scrollable block overflow computes visible inline overflow to auto': '.label { overflow-inline: visible; overflow-block: hidden; text-overflow: ellipsis; }',
        'vertical writing uses the second shorthand value': '.label { writing-mode: vertical-rl; overflow: visible clip; text-overflow: ellipsis; }',
        'inherited writing mode can set the inline axis': '.vertical { writing-mode: vertical-rl; .label { overflow: visible clip; text-overflow: ellipsis; } }',
        'an important logical longhand wins over a physical reset': '.label { overflow-inline: clip !important; overflow-x: visible; text-overflow: ellipsis; }',
        'a stylesheet can set overflow in another rule for the same selector': '.label { overflow: clip; } @media print { .label { text-overflow: ellipsis; } }',
        'a substitution can replace both shorthand components': '.label { overflow: visible var(--block); text-overflow: ellipsis; }',
        'revert-layer can obtain non-visible overflow from a different layer': '.label { overflow: revert-layer; text-overflow: ellipsis; }',
        'a later text-overflow value replaces ellipsis': '.label { text-overflow: ellipsis; text-overflow: clip; }',
        'a later all reset also clears ellipsis': '.label { text-overflow: ellipsis; all: unset; }',
        'a keyframe uses overflow from its animated element': '@keyframes truncate { to { text-overflow: ellipsis; } } .label { overflow: hidden; animation: truncate 1s; }',
    },
    reject: {
        'separate blocks with the same media test share the cascade': {
            code: `@media (width >= 40rem) { .label { overflow: clip; } }
@media (width >= 40rem) { .label { overflow: visible;
«text-overflow: ellipsis;» } }`,
            text: 'Set non-visible inline overflow to make "text-overflow: ellipsis" take effect',
        },
        'missing overflow when only white-space nowrap is present': { code: '.label { white-space: nowrap; «text-overflow: ellipsis;» }' },
        'parent overflow hidden does not satisfy local overflow requirement': { code: '.list { overflow: hidden; .label { white-space: nowrap; «text-overflow: ellipsis;» } }' },
        'clip on the block axis leaves the horizontal inline axis visible': {
            code: `.label {
«text-overflow: ellipsis;»
overflow: visible clip;
}`,
        },
        'vertical writing mode can leave overflow-y visible': {
            code: `.label {
«text-overflow: ellipsis;»
writing-mode: vertical-lr; overflow: clip visible;
}`,
        },
        'logical longhands participate in the shorthand cascade': {
            code: `.label {
«text-overflow: ellipsis;»
overflow: clip; overflow-inline: visible;
}`,
        },
        'physical and logical longhands share computed values': {
            code: `.label {
«text-overflow: ellipsis;»
writing-mode: horizontal-tb; overflow-inline: clip; overflow-x: visible;
}`,
        },
        'sideways writing uses the vertical inline axis': {
            code: `.label {
«text-overflow: ellipsis;»
writing-mode: sideways-lr; overflow-x: clip;
}`,
        },
        'important overflow wins over a later shorthand': {
            code: `.label {
«text-overflow: ellipsis;»
overflow-inline: visible !important; overflow: clip;
}`,
        },
        'a later rule for the same selector can clear overflow': {
            code: `.label {
«text-overflow: ellipsis;»
} .label { overflow: hidden; } .label { overflow-inline: visible; overflow-block: clip;
}`,
        },
        'an all reset clears earlier overflow': {
            code: `.label { overflow: hidden; all: unset;
«text-overflow: ellipsis;» }`,
        },
    },
});
