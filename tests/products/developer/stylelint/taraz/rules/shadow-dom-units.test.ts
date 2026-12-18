import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('shadow-dom-units', {
    setting: [{ '/^(font|font-size|line-height)$/i': ['px'] }, { ignoreProperties: ['--host-gap'] }],
    accept: {
        'rem and rlh inside Light DOM ::part selector': 'x-card::part(title) { font-size: 1rem; line-height: 1.5rlh; }',
        'px and em inside :host Shadow DOM': '@layer components { :host { font-size: 14px; padding: 0.5em; } }',
        'custom property matched by ignoreProperties in Shadow DOM': ':host { --host-gap: 1rem; }',
    },
    reject: {
        'px on font-size in Light DOM': { code: '.title { font-size: «16px»; }', messages: /unit "px" for property "font-size"/v },
        'root-relative font metric units inside :host Shadow DOM': { code: ':host { padding: «1rcap»; gap: «2ric»; margin: «3rch» «4rex»; }', messages: [/unit "rcap" for property "padding"/v, /unit "ric" for property "gap"/v, /unit "rch" for property "margin"/v, /unit "rex" for property "margin"/v] },
        'rem inside :host Shadow DOM': { code: ':host { padding: «1rem»; }' },
        'rlh inside ::slotted Shadow DOM': { code: '::slotted(p) { line-height: «1.5rlh»; }' },
        'rem in @media query inside Shadow DOM stylesheet': { code: ':host { display: block; } @media (width >= «40rem») { .box { padding: 8px; } }', messages: /unit "rem" in @media/v },
    },
});

testRule('shadow-dom-units', {
    setting: [{ '/^font-size$/i': ['px'] }, { isolated: { '/.*/': ['rem'] }, mode: 'merge' }],
    reject: { 'both light px and isolated rem rules in merge mode': { code: ':host { font-size: «14px»; padding: «1rem»; }', messages: [/unit "px" for property "font-size"/v, /unit "rem" for property "padding"/v] } },
});
