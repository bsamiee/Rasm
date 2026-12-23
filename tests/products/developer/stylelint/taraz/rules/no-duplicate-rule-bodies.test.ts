import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-duplicate-rule-bodies', {
    accept: {
        'declarations differing in !important': '.card { color: currentcolor; } .banner { color: currentcolor !important; }',
        'intervening override breaking adjacency': '.card { color: currentcolor; } .card.banner { color: transparent; } .banner { color: currentcolor; }',
        'conflicting shorthand and longhand in reversed order': '.card { overflow-inline: clip; overflow: visible; } .banner { overflow: visible; overflow-inline: clip; }',
        'blocks sharing only a suffix rather than a prefix': '.card { display: block; color: currentcolor; } .banner { display: grid; color: currentcolor; }',
        'custom properties differing only in case': '.card { --Tone: currentcolor; } .banner { --tone: currentcolor; }',
        'string values differing in internal whitespace': '.card::before { content: "a  b"; } .banner::before { content: "a b"; }',
        'vendor pseudo-elements that invalidate a shared selector list': 'input::-webkit-slider-thumb { margin-inline: 0; } input::-moz-range-thumb { margin-inline: 0; }',
        'selectors differing in :has() support': '.card { opacity: 1; } .banner:has(img) { opacity: 1; }',
        'selectors differing in :not() argument list support': '.card:not(.compact) { opacity: 1; } .banner:not(.wide, .compact) { opacity: 1; }',
        'selectors differing in a :not() pseudo-class and argument list': '.card:not(:checked) { opacity: 1; } .banner:not(.wide, .compact) { opacity: 1; }',
        'invalid property hack alongside standard property': '.card { *color: currentcolor; } .banner { color: currentcolor; }',
        'prefix rule followed by direct revert-rule': '.card { color: currentcolor; } .banner { color: currentcolor; color: revert-rule; }',
        'prefix rule followed by escaped revert-rule in fallback': String.raw`.card { color: currentcolor; } .banner { color: currentcolor; all: var(--rollback, revert\2d rule); }`,
        'prefix rule followed by custom function returning revert-rule': '@function --rollback() { result: revert-rule; } .card { color: currentcolor; } .banner { color: currentcolor; all: --rollback(); }',
        'rules in different layers': '@layer base { .card { opacity: 1; } } @layer theme { .banner { opacity: 1; } }',
        'rules in different scopes': '@scope (.dialog) { .card { opacity: 1; } } @scope (.drawer) { .banner { opacity: 1; } }',
        'duplicate keyframe stops': '@keyframes blink { 0% { opacity: 0; } 100% { opacity: 0; } }',
        'rules containing only nested child rules': '.card { .title { line-height: 1; } } .banner { .title { line-height: 1; } }',
        'rules separated by a comment': '.card { opacity: 1; } /* break */ .banner { opacity: 1; }',
        'rule containing a nested @media alongside flat rule': '.card { opacity: 1; @media (hover: hover) { opacity: 0; } } .banner { opacity: 1; }',
        'adjacent rules with the same canonical selector': '.card { opacity: 1; } .card { opacity: 1; }',
        'functions differing in default value': '@function --a(--x <number>: 2) { result: var(--x); } @function --b(--y <number>: 3) { result: var(--y); }',
        'functions with inherit parameter defaults': '@function --a(--x: inherit) { result: var(--x); } @function --b(--y: inherit) { result: var(--y); }',
        'functions differing in whether default references sibling parameter': '@function --a(--x: var(--y), --y: 1) { result: var(--x); } @function --b(--m: var(--y), --n: 1) { result: var(--m); }',
        'functions setting local custom property to inherit': '@function --a() { --x: inherit; result: var(--x); } @function --b() { --y: inherit; result: var(--y); }',
        'functions differing in whether local shadows a parameter': '@function --a(--x: 2) { --x: 3; result: var(--x); } @function --b(--y: 2) { --z: 3; result: var(--y); }',
        'functions differing in return type': '@function --a(--x <number>) returns <integer> { result: var(--x); } @function --b(--y <number>) returns <number> { result: var(--y); }',
        'functions differing in operand order': '@function --a(--x, --y) { result: calc(var(--x) - var(--y)); } @function --b(--m, --n) { result: calc(var(--n) - var(--m)); }',
        'functions reading free custom properties differing in case': '@function --a(--x) { result: calc(var(--x) + var(--outer)); } @function --b(--y) { result: calc(var(--y) + var(--Outer)); }',
        'functions reading dynamic var(var(...))': '@function --a(--x) { result: var(var(--x)); } @function --b(--y) { result: var(var(--y)); }',
        'functions calling another custom function': '@function --a(--x) { result: --other(var(--x)); } @function --b(--y) { result: --other(var(--y)); }',
        'functions calling contextual random()': '@function --a(--x) { result: random(0, var(--x)); } @function --b(--y) { result: random(0, var(--y)); }',
        'function overridden by a later definition': '@function --a() { result: 1; } @function --b() { result: 1; } @function --a() { result: 2; }',
        'functions in different layers': '@layer base { @function --a() { result: 1; } } @layer theme { @function --b() { result: 1; } }',
        'functions differing in conditional statement order': '@function --a() { result: 1; @media (width > 30em) { result: 2; } } @function --b() { @media (width > 30em) { result: 2; } result: 1; }',
        'functions differing in media condition': '@function --a() { result: 1; @media (width > 30em) { result: 2; } } @function --b() { result: 1; @media (width > 40em) { result: 2; } }',
    },
    reject: {
        'identical rule bodies differing only in property casing': {
            code: `.card { padding-inline: var(--gap); }
«.banner» { PADDING-INLINE: var(--gap); }`,
            messages: /repeat "\.card"/v,
            fixed: '.card, .banner { padding-inline: var(--gap); }',
        },
        'rule starting with the exact prefix of the preceding rule': {
            code: `@layer cards {
.card { display: block; display: grid; padding: var(--gap); }
«.banner» { display: block; display: grid; padding: var(--gap); padding-inline: 0; }
}`,
            messages: /starts with the declarations of "\.card"/v,
            fixed: `@layer cards {
.card, .banner { display: block; display: grid; padding: var(--gap); }
.banner { padding-inline: 0; }
}`,
        },
        'adjacent nested rules with identical bodies': {
            code: `.parent {
&:hover { color: currentcolor; }
«&:focus» { color: currentcolor; }
}`,
            messages: /repeat "&:hover"/v,
            fixed: `.parent {
&:hover, &:focus { color: currentcolor; }
}`,
        },
        'functions duplicating bodies under nested @media and @supports': {
            code: `@function --scale(--x) { --base: var(--x); @media (width > 30em) { @supports (display: grid) { --base: calc(2 * var(--x)); } } result: var(--base); }
«@function --space(--y)» { --step: var(--y); @media (width > 30em) { @supports (display: grid) { --step: calc(2 * var(--y)); } } result: var(--step); }`,
            messages: /repeats the implementation of "--scale"/v,
        },
        'functions duplicating bodies with renamed typed parameters': {
            code: `@function --scale(--factor <number>) returns <length> { result: calc(var(--factor) * 2rem); }
«@function --space(--amount <number>) returns <length>» { result: calc(var(--amount) * 2rem); }`,
            messages: /repeats the implementation of "--scale"/v,
        },
        'functions duplicating bodies with renamed cross-referencing defaults': {
            code: `@function --scale(--x: var(--y), --y: 1) { --base: calc(var(--x) + var(--y)); result: var(--base); }
«@function --space(--a: var(--b), --b: 1)» { --step: calc(var(--a) + var(--b)); result: var(--step); }`,
            messages: /repeats the implementation of "--scale"/v,
        },
        'functions duplicating bodies through CSS-escaped parameter references': {
            code: String.raw`@function --scale(--factor <number>: 2) { result: calc(var(--f\61 ctor) * 2rem); }
«@function --space(--amount <number>: 2)» { result: calc(var(--amount) * 2rem); }`,
            messages: /repeats the implementation of "--scale"/v,
        },
    },
});
