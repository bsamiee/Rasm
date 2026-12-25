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
        'identical values whose brackets never close': { code: '.card { inline-size: calc(1px {2px); }\n«.banner» { inline-size: calc(1px {2px); }', messages: /repeat "\.card"/v, fixed: '.card, .banner { inline-size: calc(1px {2px); }' },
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

testRule('no-repeated-if-expression', {
    accept: {
        'two declarations sharing an if(media(...)) condition under default threshold 3': '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 40rem): 4px; else: 12px); }',
        'three declarations with distinct if() conditions': '.card { padding: if(media(width < 40rem): 8px; else: 16px); gap: if(media(width < 50rem): 4px; else: 12px); margin: if(media(width < 60rem): 0; else: 8px); }',
        'identical if(media(...)) conditions across separate rules': '.a { padding: if(media(width < 40rem): 8px; else: 16px); } .b { gap: if(media(width < 40rem): 4px; else: 12px); } .c { margin: if(media(width < 40rem): 0; else: 8px); }',
        'style() string literals differing in internal whitespace': '.card { padding: if(style(--mode: "a  b"): 8px); gap: if(style(--mode: "a b"): 4px); margin: if(style(--mode: "a   b"): 0); }',
        'repeated fallback declarations for the same property counted once': '.card { gap: if(media(width < 40rem): 4px); GAP: if(media(width < 40rem): 2px); gap: if(media(width < 40rem): 6px); }',
        'unreachable branches placed after else': '.card { padding: if(else: 8px; media(width < 40rem): 1px); gap: if(else: 4px; media(width < 40rem): 2px); margin: if(else: 0; media(width < 40rem): 3px); }',
        'cyclic style() query on the custom property being declared': '.card { --tone: if(style(--tone: dark): dark; else: light); color: if(style(--tone: dark): white); outline-color: if(style(--tone: dark): gold); }',
    },
    reject: {
        'escaped and mixed-case if() and media() names sharing one normalized condition': { code: String.raw`.card { «padding: IF(MeDiA(width < 40rem): 8px);» gap: if(m\65 dia(width < 40rem): 4px); margin: \69 f(media(width < 40rem): 0); }`, messages: /if\(media\(width < 40rem\): \.\.\.\) across 3/v },
        'conditions differing only in token whitespace': { code: '.card { «padding: if(media(width  <  40rem): 8px);» gap: if(media(width < 40rem): 4px); margin: if(media(width < 40rem): 0); }' },
    },
});

testRule('no-repeated-if-expression', { setting: [true, { threshold: 2 }], reject: { 'two declarations sharing an if(media(...)) condition at threshold 2': { code: '.card { «padding: if(media(width < 40rem): 8px; else: 16px);» gap: if(media(width < 40rem): 4px; else: 12px); }' } } });

testRule('no-repeated-variant-rules', {
    accept: {
        'custom-property-only variant rules': '.badge[data-tone="info"] { --tone: var(--info); } .badge[data-tone="warn"] { --tone: var(--warn); } .badge[data-tone="danger"] { --tone: var(--danger); }',
        'interactive state pseudo-class variants': '.btn[data-tone="info"]:hover { color: a; background: b; } .btn[data-tone="warn"]:hover { color: c; background: d; } .btn[data-tone="danger"]:hover { color: e; background: f; }',
        'variants with diverging display modes': '.view[data-mode="grid"] { display: grid; gap: 1rem; } .view[data-mode="list"] { display: flex; gap: 1rem; } .view[data-mode="hidden"] { display: none; gap: 0; }',
        'variants with distinct declaration shapes': '.btn--a { color: var(--a); background: var(--bg); border: 0; padding: 1em; } .btn--b { color: var(--b); background: var(--bg); border: 0; padding: 1em; margin: 0; } .btn--c { color: var(--c); background: var(--bg); border: 0; padding: 1em; display: flex; }',
    },
    reject: {
        'BEM element modifiers sharing a family': { code: '«.menu__row--compact { padding: 4px; gap: 4px; }» .menu__row--wide { padding: 8px; gap: 8px; }', messages: /2 variant rules on "\.menu__row--\*"/v },
        'attribute match flags separating selector families': { code: '.badge[data-tone="info" i] { color: a; background: b; } «.badge[data-tone="warn"] { color: c; background: d; }» .badge[data-tone="danger"] { color: e; background: f; }', messages: /2 variant rules on "\.badge\[data-tone=\*\]"/v },
        'internal spaces preserved inside shared attribute values': {
            code: '.badge[data-kind="a  b"][data-tone="info"] { color: a; background: b; } «.badge[data-kind="a b"][data-tone="warn"] { color: c; background: d; }» .badge[data-kind="a b"][data-tone="danger"] { color: e; background: f; }',
            messages: /2 variant rules on "\.badge\[data-kind="a b"\]\[data-tone=\*\]"/v,
        },
        'two attribute variants duplicating standard declarations': { code: '«.badge[data-tone="info"] { color: var(--a); background: var(--b); }» .badge[data-tone="warn"] { color: var(--c); background: var(--d); }', messages: /2 variant rules on "\.badge\[data-tone=\*\]"/v },
        'three-variant cluster following an outlier in the same family': {
            code: '.badge[data-tone="reset"] { font-size: 1rem; line-height: 1.5; } «.badge[data-tone="info"] { background: var(--a); color: var(--b); }» .badge[data-tone="warn"] { background: var(--c); color: var(--d); } .badge[data-tone="danger"] { background: var(--e); color: var(--f); }',
            messages: /3 variant rules on "\.badge\[data-tone=\*\]"/v,
        },
        'prefix-overlapping BEM class modifiers canonicalized cleanly': { code: '«.btn--a.btn--ab { padding: 4px; font-size: 12px; }» .btn--b.btn--ab { padding: 8px; font-size: 14px; } .btn--c.btn--ab { padding: 12px; font-size: 16px; }', messages: /3 variant rules on "\.btn--\*\.btn--ab"/v },
        'varying attribute positioned after a shared attribute': {
            code: '«.badge[data-kind="solid"][data-tone="info"] { color: a; background: b; }» .badge[data-kind="solid"][data-tone="warn"] { color: c; background: d; } .badge[data-kind="solid"][data-tone="danger"] { color: e; background: f; }',
            messages: /3 variant rules on "\.badge\[data-kind="solid"\]\[data-tone=\*\]"/v,
        },
    },
});

testRule('no-repeated-variant-rules', {
    accept: {
        'fewer than three indexed rules': '.item:nth-child(1) { transition-delay: 0ms; } .item:nth-child(2) { transition-delay: 50ms; }',
        'periodic An+B parity selectors': '.row:nth-child(odd) { opacity: 0.9; } .row:nth-child(even) { opacity: 1; } .row:nth-child(3n+1) { opacity: 0.8; }',
        'filtered :nth-child(k of S) selectors': '.item:nth-child(1 of .active) { order: 1; } .item:nth-child(2 of .active) { order: 2; } .item:nth-child(3 of .active) { order: 3; }',
        'non-numeric keyword values across indices': '.slot:nth-child(1) { grid-area: header; } .slot:nth-child(2) { grid-area: main; } .slot:nth-child(3) { grid-area: footer; }',
        'negated :not(:nth-child(k)) selectors': '.item:not(:nth-child(1)) { order: 1; } .item:not(:nth-child(2)) { order: 2; } .item:not(:nth-child(3)) { order: 3; }',
        'indexed rules with mixed !important priorities': '.item:nth-child(1) { order: 1 !important; } .item:nth-child(2) { order: 2; } .item:nth-child(3) { order: 3; }',
        'indexed rules with numerically equivalent constant values': '.item:nth-child(1) { opacity: 0.4; } .item:nth-child(2) { opacity: .4; } .item:nth-child(3) { opacity: 4e-1; }',
    },
    reject: {
        'linear progression evaluated from CSS math functions': {
            code: '«.item:nth-child(1) { inline-size: min(2em, 3em); }» .item:nth-child(2) { inline-size: calc(2 * 2em); } .item:nth-child(3) { inline-size: 6em; }',
            messages: /3 indexed rules assigning "inline-size" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { inline-size: calc(2em * sibling-index()); }',
        },
        'exact decimal arithmetic for linear opacity progression': {
            code: '«.item:nth-child(1) { opacity: 0.1; }» .item:nth-child(2) { opacity: 0.2; } .item:nth-child(3) { opacity: 0.3; }',
            messages: /3 indexed rules assigning "opacity" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { opacity: calc(0.1 * sibling-index()); }',
        },
        'reverse :nth-last-child progression using sibling-count()': {
            code: '«.item:nth-last-child(1) { order: 2; }» .item:nth-last-child(2) { order: 4; } .item:nth-last-child(3) { order: 6; }',
            messages: /3 indexed rules assigning "order" on "\.item:nth-last-child\(\*\)".*sibling-count\(\)/v,
            fixed: '.item:nth-last-child(1), .item:nth-last-child(2), .item:nth-last-child(3) { order: calc(2 * (sibling-count() - sibling-index() + 1)); }',
        },
        'linear transition-delay progression with nonzero offset': {
            code: '«.item:nth-child(1) { transition-delay: 0ms; }» .item:nth-child(2) { transition-delay: 50ms; } .item:nth-child(3) { transition-delay: 100ms; }',
            messages: /3 indexed rules assigning "transition-delay" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { transition-delay: calc(0.05s * sibling-index() - 0.05s); }',
        },
        'sparse linear progression retaining matched indices': {
            code: '«.item:nth-child(1) { order: 2; }» .item:nth-child(3) { order: 6; } .item:nth-child(7) { order: 14; }',
            messages: /3 indexed rules assigning "order" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(3), .item:nth-child(7) { order: calc(2 * sibling-index()); }',
        },
        'nonlinear progression on pseudo-element selectors without autofixing': {
            code: '«.item:nth-child(1)::before { opacity: 0.2; }» .item:nth-child(2)::before { opacity: 0.5; } .item:nth-child(3)::before { opacity: 0.9; }',
            messages: /3 indexed rules assigning "opacity" on "\.item:nth-child\(\*\)::before".*custom property/v,
        },
        'indexed parent selectors targeting descendants without autofixing': { code: '«.item:nth-child(1) .label { order: 1; }» .item:nth-child(2) .label { order: 2; } .item:nth-child(3) .label { order: 3; }', messages: /3 indexed rules assigning "order" on "\.item:nth-child\(\*\) \.label".*custom property/v },
    },
});

testRule('no-repeated-variant-rules', {
    setting: [true, { includeNthOfType: true }],
    reject: { ':nth-of-type ladder when includeNthOfType is enabled': { code: '«li:nth-of-type(1) { z-index: 1; }» li:nth-of-type(2) { z-index: 2; } li:nth-of-type(3) { z-index: 3; }', messages: /3 indexed rules assigning "z-index" on "li:nth-of-type\(\*\)"/v } },
});
