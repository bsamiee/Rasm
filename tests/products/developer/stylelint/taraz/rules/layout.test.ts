import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-disallowed-units', {
    setting: [{ '/^(font|font-size|line-height)$/i': ['px'] }, { ignoreProperties: ['--host-gap'] }],
    accept: { 'rem and rlh inside Light DOM ::part selector': 'x-card::part(title) { font-size: 1rem; line-height: 1.5rlh; }', 'px and em inside :host Shadow DOM': '@layer components { :host { font-size: 14px; padding: 0.5em; } }' },
    reject: {
        'px on font-size in Light DOM': { code: '.title { font-size: «16px»; }', messages: /unit "px" for property "font-size"/v },
        'root-relative font metric units inside :host Shadow DOM': { code: ':host { padding: «1rcap»; gap: «2ric»; margin: «3rch» «4rex»; }', messages: [/unit "rcap" for property "padding"/v, /unit "ric" for property "gap"/v, /unit "rch" for property "margin"/v, /unit "rex" for property "margin"/v] },
        'same rem value in a shadow declaration and an ignored custom property': { code: ':host { --host-gap: 1rem; padding: «1rem»; }', messages: /unit "rem" for property "padding"/v },
        'rlh inside ::slotted Shadow DOM': { code: '::slotted(p) { line-height: «1.5rlh»; }' },
        'rem in @media query inside Shadow DOM stylesheet': { code: ':host { display: block; } @media (width >= «40rem») { .box { padding: 8px; } }', messages: /unit "rem" in @media/v },
    },
});

testRule('no-disallowed-units', {
    setting: [{ '/^font-size$/i': ['px'] }, { isolated: { '/.*/': ['rem'] }, mode: 'merge' }],
    reject: { 'both light px and isolated rem rules in merge mode': { code: ':host { font-size: «14px»; padding: «1rem»; }', messages: [/unit "px" for property "font-size"/v, /unit "rem" for property "padding"/v] } },
});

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
        'sign set for the root inside a selector list': ':where(:root, [dir]) { --dir: 1; &:dir(rtl) { --dir: -1; } } .tip { inset-inline-start: 0; translate: calc(var(--dir, 1) * -50%) 0; }',
        'sign set for the shadow host inside a selector list': ':is(.frame, :host):dir(rtl) { --dir: -1; } .tip { inset-inline-start: 0; translate: calc(var(--dir, 1) * -50%) 0; }',
        'explicit inherit keeping inherited directional sign': ':root:dir(rtl) { --dir: -1; } .tip { --dir: inherit; inset-inline-start: 50%; translate: calc(var(--dir) * -50%) 0; }',
    },
    reject: {
        'responsive :dir(rtl) override leaving the base media range unguarded': { code: '.tip { inset-inline-start: 50%; translate: «-50%» 0; } @media (width < 700px) { .tip:dir(rtl) { translate: 50% 0; } }', messages: /Rule "\.tip" pairs .* translation "-50%"/v },
        'directional property set only on an unrelated selector': { code: '.other:dir(rtl) { --dir: -1; } .tip { inset-inline-start: 50%; translate: «calc(var(--dir, 1) * -50%)» 0; }' },
        'sign set for a list whose selectors reach below the root': { code: ':where(:root .frame, :root.wide):dir(rtl) { --dir: -1; } .tip { inset-inline-start: 0; translate: «calc(var(--dir, 1) * -50%)» 0; }' },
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

testRule('no-overflowing-grid-tracks', {
    accept: { 'auto-fit with min(100%, ...) floor': '.grid { grid-template-columns: repeat(auto-fit, minmax(min(100%, 240px), 1fr)); }', 'runtime-dependent length-percentage floor': '.a{grid-template-columns: repeat(auto-fit, minmax(calc(200px + 10%), 1fr));}' },
    reject: {
        'wraps bare fractions beside named lines and protected function arguments': {
            code: '.grid { grid-template-columns: [col-1fr] «1fr» fit-content(2fr) «3fr» --tracks(4fr) minmax(0, 5fr); }',
            messages: [/"1fr" outside minmax\(\)/v, /"3fr" outside minmax\(\)/v],
            fixed: '.grid { grid-template-columns: [col-1fr] minmax(0, 1fr) fit-content(2fr) minmax(0, 3fr) --tracks(4fr) minmax(0, 5fr); }',
        },
        'bare fr inside repeat() and if()': { code: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, «1fr»); else: minmax(0, 1fr)); }', fixed: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, minmax(0, 1fr)); else: minmax(0, 1fr)); }' },
        'both shorthand axes in source order': { code: '.grid { grid-template: «1fr» / «2fr»; }', fixed: '.grid { grid-template: minmax(0, 1fr) / minmax(0, 2fr); }' },
        'unbounded fixed minimum inside auto-fill repeat': { code: '.grid { grid-template-columns: repeat(auto-fill, «minmax(240px, 1fr)»); }', messages: /fixed minimum in "minmax\(240px, 1fr\)"/v, fixed: '.grid { grid-template-columns: repeat(auto-fill, minmax(min(100%, 240px), 1fr)); }' },
        'fixed fallback of a variable minimum': { code: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, «240px»), 1fr));}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, min(100%, 240px)), 1fr));}' },
        'fixed minimum inside an if() branch': { code: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): «240px»; else: 20%), 1fr));}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): min(100%, 240px); else: 20%), 1fr));}' },
        'evaluable calc() length floor preserving formula': { code: '.a{grid-template-columns: repeat(auto-fit, «minmax(calc(250px + 2px), 1fr)»);}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(min(100%, calc(250px + 2px)), 1fr));}' },
    },
});

testRule('no-overflowing-grid-tracks', {
    setting: [true, { axes: ['columns'], ignoreSelectors: ['.legacy'] }],
    accept: { 'row track excluded when axes only includes columns': '.grid { grid-auto-rows: 1fr; }', 'shorthand fallback retains row exclusion': '.grid { grid-template: var(--tracks, 1fr / minmax(0, 1fr)); }', 'selector matched by ignoreSelectors': '.legacy { grid-template-columns: 1fr; }' },
    reject: {
        'column axis inside each shorthand if() branch': { code: '.grid { grid-template: if(style(--dense: 1): 1fr / «2fr»; else: 3fr / «4fr»); }', fixed: '.grid { grid-template: if(style(--dense: 1): 1fr / minmax(0, 2fr); else: 3fr / minmax(0, 4fr)); }' },
        'column axis inside a shorthand var() fallback': { code: '.grid { grid-template: var(--tracks, 1fr / «2fr»); }', fixed: '.grid { grid-template: var(--tracks, 1fr / minmax(0, 2fr)); }' },
    },
});

testRule('no-unbounded-field-sizing', {
    accept: { 'field-sizing on select bounded by its options': 'select { field-sizing: content; }', 'field-sizing: content bounded by max-inline-size': 'textarea { field-sizing: content; max-inline-size: 40ch; }' },
    reject: { 'unbounded field-sizing: content': { code: 'input { «field-sizing: content;» }', messages: /maximum size/v } },
});

testRule('require-ellipsis-overflow', {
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
