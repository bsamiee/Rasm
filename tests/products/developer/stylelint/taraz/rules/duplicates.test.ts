import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-duplicate-rule-bodies', {
    accept: {
        'two unrelated components with matching declarations': '.card { display: grid; gap: 1rem; } .banner { display: grid; gap: 1rem; }',
        'a shared ancestor with different subjects': '.grid { & .picture { display: block; } & .title { display: block; } }',
        'an unrelated prefix': '.card { display: grid; } .banner { display: grid; gap: 1rem; }',
        'a rollback hidden behind a substitution': '.card:hover { color: currentcolor; } .card:focus { color: currentcolor; color: var(--rollback); }',
        'independent calls through a custom function': '.a:hover { opacity: --pick(); } .a:focus { opacity: --pick(); }',
        'independent random draws': '.a:hover { opacity: random(0, 1); } .a:focus { opacity: random(0, 1); }',
        'declarations differing in !important': '.card:hover { color: currentcolor; } .card:focus { color: currentcolor !important; }',
        'intervening override breaking adjacency': '.card:hover { color: currentcolor; } .card.banner { color: transparent; } .card:focus { color: currentcolor; }',
        'conflicting shorthand and longhand in reversed order': '.card:hover { overflow-inline: clip; overflow: visible; } .card:focus { overflow: visible; overflow-inline: clip; }',
        'blocks sharing only a suffix rather than a prefix': '.card:hover { display: block; color: currentcolor; } .card:focus { display: grid; color: currentcolor; }',
        'custom properties differing only in case': '.card:hover { --Tone: currentcolor; } .card:focus { --tone: currentcolor; }',
        'string values differing in internal whitespace': '.card::before { content: "a  b"; } .banner::before { content: "a b"; }',
        'vendor pseudo-elements that invalidate a shared selector list': 'input::-webkit-slider-thumb { margin-inline: 0; } input::-moz-range-thumb { margin-inline: 0; }',
        'selectors differing in :has() support': '.card { opacity: 1; } .banner:has(img) { opacity: 1; }',
        'selectors differing in :not() argument list support': '.card:not(.compact) { opacity: 1; } .banner:not(.wide, .compact) { opacity: 1; }',
        'selectors differing in a :not() pseudo-class and argument list': '.card:not(:checked) { opacity: 1; } .banner:not(.wide, .compact) { opacity: 1; }',
        'invalid property hack alongside standard property': '.card { *color: currentcolor; } .banner { color: currentcolor; }',
        'prefix rule followed by direct revert-rule': '.card:hover { color: currentcolor; } .card:focus { color: currentcolor; color: revert-rule; }',
        'prefix rule followed by escaped revert-rule in fallback': String.raw`.card:hover { color: currentcolor; } .card:focus { color: currentcolor; all: var(--rollback, revert\2d rule); }`,
        'prefix rule followed by custom function returning revert-rule': '@function --rollback() { result: revert-rule; } .card:hover { color: currentcolor; } .card:focus { color: currentcolor; all: --rollback(); }',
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
            code: `.card:hover { padding-inline: var(--gap); }
«.card:focus» { PADDING-INLINE: var(--gap); }`,
            messages: /repeat "\.card:hover"/v,
            fixed: '.card:hover, .card:focus { padding-inline: var(--gap); }',
        },
        'identical values whose brackets never close': { code: '.card:hover { inline-size: calc(1px {2px); }\n«.card:focus» { inline-size: calc(1px {2px); }', messages: /repeat "\.card:hover"/v, fixed: '.card:hover, .card:focus { inline-size: calc(1px {2px); }' },
        'rule starting with the exact prefix of the preceding rule': {
            code: `@layer cards {
.card:hover { display: block; display: grid; padding: var(--gap); }
«.card:focus» { display: block; display: grid; padding: var(--gap); padding-inline: 0; }
}`,
            messages: /starts with the declarations of "\.card:hover"/v,
            fixed: `@layer cards {
.card:hover, .card:focus { display: block; display: grid; padding: var(--gap); }
.card:focus { padding-inline: 0; }
}`,
        },
        'a comment on the second declaration stays attached': { code: '.a:hover { color: currentcolor; } «.a:focus» { color: /* label */ currentcolor; }' },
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
        'a shared later condition reached from different branches': '.a { padding: if(media(print): 0; media(hover): 1em); gap: if(media(screen): 0; media(hover): 1em); margin: if(media(hover): 1em); }',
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
        'one report for a shared chain of conditions': { code: '.a { «width: if(media(print): 1em; media(screen): 2em);» height: if(media(print): 2em; media(screen): 3em); gap: if(media(print): 3em; media(screen): 4em); }', messages: /media\(print\)/v },
        'conditions differing only in token whitespace': { code: '.card { «padding: if(media(width  <  40rem): 8px);» gap: if(media(width < 40rem): 4px); margin: if(media(width < 40rem): 0); }' },
    },
});

testRule('no-repeated-if-expression', { setting: [true, { threshold: 2 }], reject: { 'two declarations sharing an if(media(...)) condition at threshold 2': { code: '.card { «padding: if(media(width < 40rem): 8px; else: 16px);» gap: if(media(width < 40rem): 4px; else: 12px); }' } } });

testRule('no-repeated-variant-rules', {
    accept: {
        'independent draws from the same range': '.a--s { gap: random(1px, 2px); padding: random(1px, 2px); } .a--l { gap: random(3px, 4px); padding: random(3px, 4px); }',
        'property-specific alignment keywords': '.a--s { justify-items: start; align-self: start; } .a--l { justify-items: center; align-self: center; }',
        'independent values on the same property names': '.badge[data-tone="info"] { color: var(--a); background: var(--b); } .badge[data-tone="warn"] { color: var(--c); background: var(--d); }',
        'only the unrelated properties change': '.btn--a { padding: 0; margin: 0; font-size: 1em; } .btn--b { padding: 0; margin: 0; font-size: 2em; }',
        'negated attribute tests': '.a:not([data-size="small"]) { padding: 1em; gap: 1em; } .a:not([data-size="large"]) { padding: 2em; gap: 2em; }',
        'custom-property-only variant rules': '.badge[data-tone="info"] { --tone: var(--info); } .badge[data-tone="warn"] { --tone: var(--warn); } .badge[data-tone="danger"] { --tone: var(--danger); }',
        'interactive state pseudo-class variants': '.btn[data-tone="info"]:hover { color: a; background: b; } .btn[data-tone="warn"]:hover { color: c; background: d; } .btn[data-tone="danger"]:hover { color: e; background: f; }',
        'variants with diverging display modes': '.view[data-mode="grid"] { display: grid; gap: 1rem; } .view[data-mode="list"] { display: flex; gap: 1rem; } .view[data-mode="hidden"] { display: none; gap: 0; }',
        'variants with distinct declaration shapes': '.btn--a { color: var(--a); background: var(--bg); border: 0; padding: 1em; } .btn--b { color: var(--b); background: var(--bg); border: 0; padding: 1em; margin: 0; } .btn--c { color: var(--c); background: var(--bg); border: 0; padding: 1em; display: flex; }',
    },
    reject: {
        'BEM element modifiers sharing a family': { code: '«.menu__row--compact { padding: 4px; gap: 4px; }» .menu__row--wide { padding: 8px; gap: 8px; }', messages: /2 variant rules on "\.menu__row--\*"/v },
        'attribute match flags separating selector families': {
            code: '.badge[data-tone="info" i] { color: var(--a); border-color: var(--a); } «.badge[data-tone="warn"] { color: var(--c); border-color: var(--c); }» .badge[data-tone="danger"] { color: var(--e); border-color: var(--e); }',
            messages: /2 variant rules on "\.badge\[data-tone=\*\]"/v,
        },
        'internal spaces preserved inside shared attribute values': {
            code: '.badge[data-kind="a  b"][data-tone="info"] { color: var(--a); border-color: var(--a); } «.badge[data-kind="a b"][data-tone="warn"] { color: var(--c); border-color: var(--c); }» .badge[data-kind="a b"][data-tone="danger"] { color: var(--e); border-color: var(--e); }',
            messages: /2 variant rules on "\.badge\[data-kind="a b"\]\[data-tone=\*\]"/v,
        },
        'two attribute variants duplicating standard declarations': { code: '«.badge[data-tone="info"] { color: var(--a); border-color: var(--a); }» .badge[data-tone="warn"] { color: var(--c); border-color: var(--c); }', messages: /2 variant rules on "\.badge\[data-tone=\*\]"/v },
        'three-variant cluster following an outlier in the same family': {
            code: '.badge[data-tone="reset"] { font-size: 1rem; line-height: 1.5; } «.badge[data-tone="info"] { color: var(--a); border-color: var(--a); }» .badge[data-tone="warn"] { color: var(--c); border-color: var(--c); } .badge[data-tone="danger"] { color: var(--e); border-color: var(--e); }',
            messages: /3 variant rules on "\.badge\[data-tone=\*\]"/v,
        },
        'prefix-overlapping BEM class modifiers canonicalized cleanly': { code: '«.btn--a.btn--ab { padding: 4px; gap: 4px; }» .btn--b.btn--ab { padding: 8px; gap: 8px; } .btn--c.btn--ab { padding: 12px; gap: 12px; }', messages: /3 variant rules on "\.btn--\*\.btn--ab"/v },
        'varying attribute positioned after a shared attribute': {
            code: '«.badge[data-kind="solid"][data-tone="info"] { color: var(--a); border-color: var(--a); }» .badge[data-kind="solid"][data-tone="warn"] { color: var(--c); border-color: var(--c); } .badge[data-kind="solid"][data-tone="danger"] { color: var(--e); border-color: var(--e); }',
            messages: /3 variant rules on "\.badge\[data-kind="solid"\]\[data-tone=\*\]"/v,
        },
    },
});

testRule('no-repeated-variant-rules', {
    accept: {
        'an irregular sequence on pseudo-elements': '.item:nth-child(1)::before { opacity: 0.2; } .item:nth-child(2)::before { opacity: 0.5; } .item:nth-child(3)::before { opacity: 0.9; }',
        'positions of ancestors': '.item:nth-child(1) .label { order: 1; } .item:nth-child(2) .label { order: 2; } .item:nth-child(3) .label { order: 3; }',
        'incompatible length units': '.item:nth-child(1) { width: 1em; } .item:nth-child(2) { width: 2rem; } .item:nth-child(3) { width: 3px; }',
        'a slope without a finite decimal expansion': '.item:nth-child(1) { order: 1; } .item:nth-child(4) { order: 2; } .item:nth-child(7) { order: 3; }',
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
        'custom properties retain their substitution grammar': { code: '«.a:nth-child(1) { --size: 1; }» .a:nth-child(2) { --size: 2; } .a:nth-child(3) { --size: 3; }', messages: /sibling-index/v },
    },
});

testRule('no-repeated-variant-rules', {
    setting: [true, { includeNthOfType: true }],
    accept: { 'type positions do not count every sibling': 'li:nth-of-type(1) { z-index: 1; } li:nth-of-type(2) { z-index: 2; } li:nth-of-type(3) { z-index: 3; }' },
    reject: { 'type variants repeating the same measurement': { code: '«li:nth-of-type(1) { gap: 1rem; padding: 1rem; }» li:nth-of-type(2) { gap: 2rem; padding: 2rem; } li:nth-of-type(3) { gap: 3rem; padding: 3rem; }', messages: /3 variant rules on "li:nth-of-type\(\*\)"/v } },
});
