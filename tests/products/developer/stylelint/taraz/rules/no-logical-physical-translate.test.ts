import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-logical-physical-translate', {
    accept: {
        'canceling horizontal percentage calc()': '.tip { inset-inline-start: 50%; translate: calc(50% - 50%) 0; }',
        'canceling absolute length calc()': '.tip[data-side=inline-end] { transform: translateX(calc(1in - 96px)); }',
        'vertical translation only': '.tip { inset-inline-start: 50%; translate: 0 -50%; }',
        'zero horizontal percentage translation': '.tip { inset-inline-start: 50%; translate: 0% -50%; }',
        'vertical motion in conditional if() translations': '.tip { inset-inline-start: 50%; translate: if(media(width > 500px): 0 50%; else: 0 -50%); }',
        ':dir()-scoped sign property in transform translateX': ':root:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; transform: translateX(calc(var(--dir) * -50%)); }',
        'sibling :dir(rtl) override': '.tip { inset-inline-start: 50%; translate: -50% 0; } .tip:dir(rtl) { translate: 50% 0; }',
        'escaped :dir(rtl) override in the same rule': String.raw`.tip { inset-inline-start: 50%; translate: -50% 0; &:\64 ir(rtl) { translate: 50% 0; } }`,
        'direction override under the same media range': '@media (width < 700px) { .tip { inset-inline-start: 50%; translate: -50% 0; } } @media (width < 700px) { .tip:dir(rtl) { translate: 50% 0; } }',
        'nested &:dir(rtl) preserving subject of a complex selector': '.list { & .tip { inset-inline-start: 50%; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } } }',
        'rule scoped directly to :dir(ltr)': '.tip:dir(ltr) { inset-inline-start: 50%; translate: -50% 0; }',
        'auto inset-inline-start': '.tip { inset-inline-start: auto; translate: -50% 0; }',
        'local directional sign overridden under &:dir(rtl)': '.tip { --dir: 1; inset-inline-start: 50%; translate: calc(var(--dir) * -50%) 0; &:dir(rtl) { --dir: -1; } }',
        'explicit inherit keeping inherited directional sign': ':root:dir(rtl) { --dir: -1; } .tip { --dir: inherit; inset-inline-start: 50%; translate: calc(var(--dir) * -50%) 0; }',
    },
    reject: {
        'responsive :dir(rtl) override leaving the base media range unguarded': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0; } @media (width < 700px) { .tip:dir(rtl) { translate: 50% 0; } }', messages: /Rule "\.tip" pairs .* translation "-50%"/v },
        'directional property set only on an unrelated selector': { code: '.other:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; translate: «calc(var(--dir, 1) * -50%)» 0; }' },
        'local numeric value shadowing inherited directional sign': { code: ':root:dir(rtl) { --dir: -1; } .tip { --dir: 1; inset-inline-start: 50%; translate: «calc(var(--dir) * -50%)» 0; }' },
        'local calc() value shadowing inherited directional sign': { code: ':root:dir(rtl) { --dir: -1; } .tip { --dir: calc(2 - 1); inset-inline-start: 50%; translate: «calc(var(--dir) * -50%)» 0; }' },
        'important local sign defeating a normal :dir(rtl) override': { code: '.tip { --dir: 1 !important; inset-inline-start: 50%; translate: «calc(var(--dir) * -50%)» 0; &:dir(rtl) { --dir: -1; } }' },
        ':dir(rtl) override gated on :hover': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0; &:hover:dir(rtl) { translate: 50% 0; } }' },
        'important base translate defeating a normal :dir(rtl) override': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0 !important; &:dir(rtl) { translate: 50% 0; } }' },
        'transform override leaving independent translate property unguarded': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0; } .tip:dir(rtl) { transform: rotate(30deg); }' },
        'descendant :has(:dir(rtl)) test not scoping the subject': { code: '.tip:has(.item:dir(rtl)) { inset-inline-start: 50%; translate: «-50%» 0; }' },
        'var() sign expression with no :dir() definition': { code: '.tip { inset-inline-start: 50%; translate: «calc(-50% * var(--dir, 1))» 0; }' },
        'inset-inline-end paired with unguarded translateX()': { code: '.tip { inset-inline-end: 0; transform: «translateX(50%)»; }' },
        'inset-inline shorthand paired with unguarded translate3d()': { code: '.tip { inset-inline: 50%; transform: «translate3d(-50%, 0, 0)»; }' },
    },
});
