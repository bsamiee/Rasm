import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-state-pseudo-class', {
    accept: {
        'attributes whose pseudo-class matches other states': 'input[checked], option[selected], button[disabled], fieldset[disabled] { color: inherit; }',
        'elements the pseudo-class treats differently': 'select[open], input[required], :is(dialog, select)[open] { color: inherit; }',
        'an unknown element': '.menu[open], :not(details)[open] { color: inherit; }',
        'an element outside the HTML namespace': ['@namespace svg "http://www.w3.org/2000/svg"; svg|details[open] { color: inherit; } svg|dialog { &[open] { color: inherit; } }', '@namespace "http://www.w3.org/2000/svg"; details[open] { color: inherit; }', '*|details[open], |dialog[open] { color: inherit; }'],
        'a fallback for browsers without the pseudo-class': '@supports not selector(:open) { details[open] { color: inherit; } }',
        'a parent element outside the scope root': 'details { @scope (.menu) { &[open] { color: inherit; } } }',
    },
    reject: {
        'each selector of a list': { code: 'details«[open]», dialog«[OPEN]» { color: inherit; }', text: 'Use ":open" for the equivalent "[open]" state', fixed: 'details:open, dialog:open { color: inherit; }' },
        'an HTML prefix beside a foreign namespace': {
            code: '@namespace html url(http://www.w3.org/1999/xhtml); @namespace svg "http://www.w3.org/2000/svg"; html|details«[open]» { color: inherit; }',
            fixed: '@namespace html url(http://www.w3.org/1999/xhtml); @namespace svg "http://www.w3.org/2000/svg"; html|details:open { color: inherit; }',
        },
        'an element list': { code: ':is(select, textarea)«[required]» { color: inherit; }', text: 'Use ":required" for the equivalent "[required]" state', fixed: ':is(select, textarea):required { color: inherit; }' },
        'escapes and comments': { code: String.raw`details:i\73(«[/*keep*/op\65 n]», .active) { color: inherit; }`, fixed: String.raw`details:i\73(:open/*keep*/, .active) { color: inherit; }` },
        'an element named by the parent rule': { code: 'details { &:is(«[open]») { color: inherit; } }', fixed: 'details { &:is(:open) { color: inherit; } }' },
    },
});
