import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('require-ellipsis-contract', {
    accept: {
        'overflow-inline clip with text-wrap nowrap': '.label { overflow-inline: clip; text-wrap: nowrap; text-overflow: ellipsis; }',
        'overflow hidden with ellipsis': '.label { overflow: hidden; text-overflow: ellipsis; }',
        'overflow auto with ellipsis': '.label { overflow: auto; text-overflow: ellipsis; }',
        'custom property overflow-inline value': '.label { overflow-inline: var(--overflow); text-overflow: ellipsis; }',
        'non-visible block overflow promoting visible inline overflow to auto': '.label { overflow-inline: visible; overflow-block: hidden; text-overflow: ellipsis; }',
        'vertical writing mode reading the second overflow shorthand axis': '.label { writing-mode: vertical-rl; overflow: visible clip; text-overflow: ellipsis; }',
        'inherited vertical writing mode from parent rule': '.vertical { writing-mode: vertical-rl; .label { overflow: visible clip; text-overflow: ellipsis; } }',
        'important logical overflow beating a later physical visible override': '.label { overflow-inline: clip !important; overflow-x: visible; text-overflow: ellipsis; }',
        'overflow established in an earlier rule for the same selector': '.label { overflow: clip; } @media print { .label { text-overflow: ellipsis; } }',
        'var() shorthand component able to set both axes': '.label { overflow: visible var(--block); text-overflow: ellipsis; }',
        'revert-layer delegating overflow to an outer layer': '.label { overflow: revert-layer; text-overflow: ellipsis; }',
        'later text-overflow declaration clearing ellipsis': '.label { text-overflow: ellipsis; text-overflow: clip; }',
        'later all reset clearing ellipsis': '.label { text-overflow: ellipsis; all: unset; }',
        'keyframe ellipsis backed by animated element overflow': '@keyframes truncate { to { text-overflow: ellipsis; } } .label { overflow: hidden; animation: truncate 1s; }',
    },
    reject: {
        'later same-media rule resetting overflow back to visible': {
            code: `@media (width >= 40rem) { .label { overflow: clip; } }
@media (width >= 40rem) { .label { overflow: visible;
«text-overflow: ellipsis;» } }`,
        },
        'missing overflow with only white-space nowrap': { code: '.label { white-space: nowrap; «text-overflow: ellipsis;» }' },
        'parent overflow hidden does not satisfy child ellipsis': { code: '.list { overflow: hidden; .label { white-space: nowrap; «text-overflow: ellipsis;» } }' },
        'clip on block axis leaving horizontal inline axis visible': { code: '.label { «text-overflow: ellipsis;» overflow: visible clip; }' },
        'vertical writing mode leaving vertical inline axis visible': { code: '.label { «text-overflow: ellipsis;» writing-mode: vertical-lr; overflow: clip visible; }' },
        'logical overflow-inline visible overriding earlier overflow clip': { code: '.label { «text-overflow: ellipsis;» overflow: clip; overflow-inline: visible; }' },
        'physical overflow-x visible overriding earlier overflow-inline clip': { code: '.label { «text-overflow: ellipsis;» writing-mode: horizontal-tb; overflow-inline: clip; overflow-x: visible; }' },
        'sideways writing mode with only horizontal overflow clipped': { code: '.label { «text-overflow: ellipsis;» writing-mode: sideways-lr; overflow-x: clip; }' },
        'important visible overflow beating a later normal clip shorthand': { code: '.label { «text-overflow: ellipsis;» overflow-inline: visible !important; overflow: clip; }' },
        'later rule clearing inline overflow while leaving block clipped': { code: '.label { «text-overflow: ellipsis;» } .label { overflow: hidden; } .label { overflow-inline: visible; overflow-block: clip; }' },
        'all reset clearing earlier overflow hidden': { code: '.label { overflow: hidden; all: unset; «text-overflow: ellipsis;» }' },
    },
});
