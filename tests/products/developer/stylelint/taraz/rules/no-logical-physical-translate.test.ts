import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-logical-physical-translate', {
    accept: {
        'equivalent percentages cancel in a horizontal translation': '.tip { inset-inline-start: 50%; translate: calc(50% - 50%) 0; }',
        'equivalent absolute lengths cancel in inline-side positioning': '.tip[data-side=inline-end] { transform: translateX(calc(1in - 96px)); }',
        'vertical percentage translation only': '.tip { inset-inline-start: 50%; translate: 0 -50%; }',
        ':dir()-scoped sign property in transform translateX': ':root:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; transform: translateX(calc(var(--dir) * -50%)); }',
        'sibling :dir(rtl) override': '.tip { inset-inline-start: 50%; translate: -50% 0; } .tip:dir(rtl) { translate: 50% 0; }',
        'escaped direction pseudo in the same selector': String.raw`.tip { inset-inline-start: 50%; translate: -50% 0; &:\64 ir(rtl) { translate: 50% 0; } }`,
        'direction override under the same media range': '@media (width < 700px) { .tip { inset-inline-start: 50%; translate: -50% 0; } } @media (width < 700px) { .tip:dir(rtl) { translate: 50% 0; } }',
        'nested &:dir(rtl) override': '.tip { inset-inline-start: 50%; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } }',
        'nested &:dir(rtl) preserves the subject of a complex selector': '.list { & .tip { inset-inline-start: 50%; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } } }',
        'rule scoped directly to :dir(ltr)': '.tip:dir(ltr) { inset-inline-start: 50%; translate: -50% 0; }',
        'auto inset-inline-start ignored': '.tip { inset-inline-start: auto; translate: -50% 0; }',
        'zero horizontal percentage translation': '.tip { inset-inline-start: 50%; translate: 0% -50%; }',
        'only vertical motion in conditional translations': '.tip { inset-inline-start: 50%; translate: if(media(width > 500px): 0 50%; else: 0 -50%); }',
        'a local directional property replaces a local default': '.tip { --dir: 1; inset-inline-start: 50%; translate: calc(var(--dir) * -50%) 0; &:dir(rtl) { --dir: -1; } }',
        'an explicit inherited value keeps the directional token': ':root:dir(rtl) { --dir: -1; } .tip { --dir: inherit; inset-inline-start: 50%; translate: calc(var(--dir) * -50%) 0; }',
    },
    reject: {
        'a responsive override leaves the rest of the media range unguarded': {
            code: '.tip { inset-inline-start: 50%; translate: «-50%» 0; } @media (width < 700px) { .tip:dir(rtl) { translate: 50% 0; } }',
            text: 'Rule ".tip" pairs logical inline placement with horizontal translation "-50%", which ignores writing direction; add a :dir() override or a var() sign set under :dir()',
        },
        'a custom property on an unrelated subject is not an inherited sign': { code: '.other:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; translate: «calc(var(--dir, 1) * -50%)» 0; }' },
        'a local number shadows the inherited directional token': {
            code: `:root:dir(rtl) { --dir: -1; } .tip { --dir: 1; inset-inline-start: 50%;
translate: «calc(var(--dir) * -50%)» 0;  }`,
        },
        'a local calculated number shadows the inherited directional token': {
            code: `:root:dir(rtl) { --dir: -1; } .tip { --dir: calc(2 - 1); inset-inline-start: 50%;
translate: «calc(var(--dir) * -50%)» 0;  }`,
        },
        'a normal direction override cannot replace an important local sign': {
            code: ` .tip { --dir: 1 !important; inset-inline-start: 50%;
translate: «calc(var(--dir) * -50%)» 0; &:dir(rtl) { --dir: -1; } }`,
        },
        'an override through an extra selector cannot cover the base rule': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0; &:hover:dir(rtl) { translate: 50% 0; } }' },
        'the important base declaration defeats a normal direction override': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0 !important; &:dir(rtl) { translate: 50% 0; } }' },
        'a transform override cannot change the independent translate property': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0; } .tip:dir(rtl) { transform: rotate(30deg); }' },
        'a descendant direction test cannot establish the subject direction': { code: '.tip:has(.item:dir(rtl)) { inset-inline-start: 50%; translate: «-50%» 0; }' },
        'var() sign expression whose property no :dir() rule sets': { code: '.tip { inset-inline-start: 50%; translate: «calc(-50% * var(--dir, 1))» 0; }' },
        'inset-inline-end with unguarded transform translateX': { code: '.tip { inset-inline-end: 0; transform: «translateX(50%)»; }' },
        'inset-inline shorthand with unguarded transform translate3d': { code: '.tip { inset-inline: 50%; transform: «translate3d(-50%, 0, 0)»; }' },
    },
});
