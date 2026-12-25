import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-unmatched-scroll-state', {
    accept: {
        'scroll-state() with matching container-type': '.sticky { container-type: scroll-state; } @container scroll-state(stuck: top) { .bar { opacity: 0.9; } }',
        'named scroll-state container query': '@container header scroll-state(stuck: top) { .bar { opacity: 0.9; } }',
    },
    reject: {
        'unnamed scroll-state() without container-type: scroll-state': { code: '«@container scroll-state(stuck: top) { .bar { opacity: 0.9; } }»', messages: /scroll-state\(\)/v },
    },
});

testRule('prefer-state-pseudo-class', {
    accept: {
        'attributes whose pseudo-class also reflects dynamic DOM state': 'input[checked], option[selected], button[disabled], fieldset[disabled] { color: inherit; }',
        'attribute with a value': 'details[open="until-found"] { color: inherit; }',
        'elements whose pseudo-class semantics differ from the attribute': 'select[open], input[required] { color: inherit; }',
        'list mixing an equivalent element with another': ':is(dialog, select)[open] { color: inherit; }',
        'selector without an element': '.menu[open] { color: inherit; }',
        'negated element': ':not(details)[open] { color: inherit; }',
        'foreign namespace prefix on the parent rule': '@namespace svg "http://www.w3.org/2000/svg"; svg|dialog { &[open] { color: inherit; } }',
        'foreign default namespace': '@namespace "http://www.w3.org/2000/svg"; details[open] { color: inherit; }',
        'element in any namespace': '*|details[open] { color: inherit; }',
        'element in no namespace': '|dialog[open] { color: inherit; }',
        '@supports not selector(:open) fallback': '@supports not selector(:open) { details[open] { color: inherit; } }',
        'nested attribute selector separated by @scope root': 'details { @scope (.menu) { &[open] { color: inherit; } } }',
    },
    reject: {
        'mixed-case [open] attributes across a selector list': { code: 'details«[open]», dialog«[OPEN]» { color: inherit; }', messages: [/":open" for the equivalent "\[open\]"/v, /":open" for the equivalent "\[open\]"/v], fixed: 'details:open, dialog:open { color: inherit; }' },
        'explicit HTML namespace prefix beside a foreign namespace': {
            code: '@namespace html url(http://www.w3.org/1999/xhtml); @namespace svg "http://www.w3.org/2000/svg"; html|details«[open]», svg|details[open] { color: inherit; }',
            fixed: '@namespace html url(http://www.w3.org/1999/xhtml); @namespace svg "http://www.w3.org/2000/svg"; html|details:open, svg|details[open] { color: inherit; }',
        },
        '[required] on an :is() list of equivalent elements': { code: ':is(select, textarea)«[required]» { color: inherit; }', messages: /":required" for the equivalent "\[required\]"/v, fixed: ':is(select, textarea):required { color: inherit; }' },
        'escaped attribute name preserving inner comment': { code: String.raw`details:i\73(«[/*keep*/op\65 n]», .active) { color: inherit; }`, fixed: String.raw`details:i\73(:open/*keep*/, .active) { color: inherit; }` },
        'nested attribute selector inheriting element type from parent': { code: 'details { &:is(«[open]») { color: inherit; } }', fixed: 'details { &:is(:open) { color: inherit; } }' },
    },
});
