import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-duplicate-rule-bodies', {
    accept: {
        'values, cascade, or order that differ': [
            '.card { color: currentcolor; } .banner { color: currentcolor !important; }',
            '.card { color: currentcolor; } .card.banner { color: transparent; } .banner { color: currentcolor; }',
            '.card { overflow-inline: clip; overflow: visible; } .banner { overflow: visible; overflow-inline: clip; }',
            '.card { display: block; color: currentcolor; } .banner { display: grid; color: currentcolor; }',
            '.card { --Tone: currentcolor; } .banner { --tone: currentcolor; }',
        ],
        'strings compared exactly': ['.card::before { content: "a  b"; } .banner::before { content: "a b"; }', '.card { content: "a  b"; } .banner { content: "a b"; }'],
        'selectors a shared list could drop or rank differently': [
            'input::-webkit-slider-thumb { margin-inline: 0; } input::-moz-range-thumb { margin-inline: 0; }',
            '.card { opacity: 1; } .banner:has(img) { opacity: 1; }',
            '.card:not(.compact) { opacity: 1; } .banner:not(.wide, .compact) { opacity: 1; }',
            '.card:not(:checked) { opacity: 1; } .banner:not(.wide, .compact) { opacity: 1; }',
        ],
        'invalid and self-reading declarations': [
            '.card { *color: currentcolor; } .banner { color: currentcolor; }',
            '.card { color: currentcolor; } .banner { color: currentcolor; color: revert-rule; }',
            String.raw`.card { color: currentcolor; } .banner { color: currentcolor; all: var(--rollback, revert\2d rule); }`,
            '@function --rollback() { result: revert-rule; } .card { color: currentcolor; } .banner { color: currentcolor; all: --rollback(); }',
        ],
        'blocks in different contexts': [
            '@layer base { .card { opacity: 1; } } @layer theme { .banner { opacity: 1; } }',
            '@scope (.dialog) { .card { opacity: 1; } } @scope (.drawer) { .banner { opacity: 1; } }',
            '@keyframes blink { 0% { opacity: 0; } 100% { opacity: 0; } }',
            '.card { .title { line-height: 1; } } .banner { .title { line-height: 1; } }',
            '.card { opacity: 1; } /* break */ .banner { opacity: 1; }',
            '.card { opacity: 1; @media (hover: hover) { opacity: 0; } } .banner { opacity: 1; }',
            '.card { opacity: 1; } .card { opacity: 1; }',
        ],
        'functions whose bindings, defaults, or types differ': [
            '@function --a(--x <number>: 2) { result: var(--x); } @function --b(--y <number>: 3) { result: var(--y); }',
            '@function --a(--x: inherit) { result: var(--x); } @function --b(--y: inherit) { result: var(--y); }',
            '@function --a(--x: var(--y), --y: 1) { result: var(--x); } @function --b(--m: var(--y), --n: 1) { result: var(--m); }',
            '@function --a() { --x: inherit; result: var(--x); } @function --b() { --y: inherit; result: var(--y); }',
            '@function --a(--x: 2) { --x: 3; result: var(--x); } @function --b(--y: 2) { --z: 3; result: var(--y); }',
            '@function --a(--x <number>) returns <integer> { result: var(--x); } @function --b(--y <number>) returns <number> { result: var(--y); }',
            '@function --a(--x, --y) { result: calc(var(--x) - var(--y)); } @function --b(--m, --n) { result: calc(var(--n) - var(--m)); }',
            '@function --a(--x) { result: calc(var(--x) + var(--outer)); } @function --b(--y) { result: calc(var(--y) + var(--Outer)); }',
        ],
        'functions that read their own name or call': [
            '@function --a(--x) { result: var(var(--x)); } @function --b(--y) { result: var(var(--y)); }',
            '@function --a(--x) { result: --other(var(--x)); } @function --b(--y) { result: --other(var(--y)); }',
            '@function --a(--x) { result: random(0, var(--x)); } @function --b(--y) { result: random(0, var(--y)); }',
        ],
        'functions with another definition, layer, or order': [
            '@function --a() { result: 1; } @function --b() { result: 1; } @function --a() { result: 2; }',
            '@layer base { @function --a() { result: 1; } } @layer theme { @function --b() { result: 1; } }',
            '@function --a() { result: 1; @media (width > 30em) { result: 2; } } @function --b() { @media (width > 30em) { result: 2; } result: 1; }',
            '@function --a() { result: 1; @media (width > 30em) { result: 2; } } @function --b() { result: 1; @media (width > 40em) { result: 2; } }',
        ],
    },
    reject: {
        'a body under nested conditions': {
            code: `@function --scale(--x) { --base: var(--x); @media (width > 30em) { @supports (display: grid) { --base: calc(2 * var(--x)); } } result: var(--base); }
«@function --space(--y)» { --step: var(--y); @media (width > 30em) { @supports (display: grid) { --step: calc(2 * var(--y)); } } result: var(--step); }`,
            text: 'This function repeats the implementation of "--scale". Share the computation while preserving argument bindings',
        },
        'the same body in another spelling': {
            code: `.card { padding-inline: var(--gap); }
«.banner» { PADDING-INLINE: var(--gap); }`,
            text: 'These declarations repeat ".card". Share the block while preserving each selector\'s specificity',
            fixed: '.card, .banner { padding-inline: var(--gap); }',
        },
        'a body that starts with the previous one': {
            code: `@layer cards {
.card { display: block; display: grid; padding: var(--gap); }
«.banner» { display: block; display: grid; padding: var(--gap); padding-inline: 0; }
}`,
            text: 'This block starts with the declarations of ".card". Share that prefix and keep the overrides after it',
            fixed: `@layer cards {
.card, .banner { display: block; display: grid; padding: var(--gap); }
.banner { padding-inline: 0; }
}`,
        },
        'nested rules': {
            code: `.parent {
&:hover { color: currentcolor; }
«&:focus» { color: currentcolor; }
}`,
            text: 'These declarations repeat "&:hover". Share the block while preserving each selector\'s specificity',
            fixed: `.parent {
&:hover, &:focus { color: currentcolor; }
}`,
        },
        'renamed parameters': {
            code: `@function --scale(--factor <number>) returns <length> { result: calc(var(--factor) * 2rem); }
«@function --space(--amount <number>) returns <length>» { result: calc(var(--amount) * 2rem); }`,
            text: 'This function repeats the implementation of "--scale". Share the computation while preserving argument bindings',
        },
        'renamed defaults that read each other': {
            code: `@function --scale(--x: var(--y), --y: 1) { --base: calc(var(--x) + var(--y)); result: var(--base); }
«@function --space(--a: var(--b), --b: 1)» { --step: calc(var(--a) + var(--b)); result: var(--step); }`,
            text: 'This function repeats the implementation of "--scale". Share the computation while preserving argument bindings',
        },
        'an escaped parameter name': {
            code: String.raw`@function --scale(--factor <number>: 2) { result: calc(var(--f\61 ctor) * 2rem); }
«@function --space(--amount <number>: 2)» { result: calc(var(--amount) * 2rem); }`,
            text: 'This function repeats the implementation of "--scale". Share the computation while preserving argument bindings',
        },
    },
});
