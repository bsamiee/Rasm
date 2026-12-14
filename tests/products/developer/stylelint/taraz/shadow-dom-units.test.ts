import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('shadow-dom-units', {
    setting: [{ '/^(font|font-size|line-height)$/i': ['px'] }, { ignoreProperties: ['--host-gap'] }],
    accept: {
        'rem and rlh inside ::part Light DOM selector': 'x-card::part(title) { font-size: 1rem; line-height: 1.5rlh; }',
        'px and em inside :host Shadow DOM': '@layer components { :host { font-size: 14px; padding: 0.5em; } }',
        'ignored custom property in Shadow DOM': ':host { --host-gap: 1rem; }',
    },
    reject: {
        'px font-size in Light DOM': { code: '.title { font-size: «16px»; }', text: 'Unexpected unit "px" for property "font-size"' },
        'cap and ideograph metrics still depend on the root': {
            code: ':host { padding: «1rcap»; gap: «2ric»; margin: «3rch» «4rex»; }',
            text: ['Unexpected unit "rcap" for property "padding"', 'Unexpected unit "ric" for property "gap"', 'Unexpected unit "rch" for property "margin"', 'Unexpected unit "rex" for property "margin"'],
        },
        'rem inside :host Shadow DOM': { code: ':host { padding: «1rem»; }' },
        'rlh inside ::slotted Shadow DOM': { code: '::slotted(p) { line-height: «1.5rlh»; }' },
        'rem in @media query inside Shadow DOM sheet': { code: ':host { display: block; } @media (width >= «40rem») { .box { padding: 8px; } }', text: 'Unexpected unit "rem" in @media inside Shadow DOM stylesheet' },
    },
});

testRule('shadow-dom-units', {
    setting: [{ '/^font-size$/i': ['px'] }, { isolated: { '/.*/': ['rem'] }, mode: 'merge' }],
    reject: {
        'both px on font-size and rem rejected in merge mode': { code: ':host { font-size: «14px»; padding: «1rem»; }', text: ['Unexpected unit "px" for property "font-size"', 'Unexpected unit "rem" for property "padding"'] },
    },
});
