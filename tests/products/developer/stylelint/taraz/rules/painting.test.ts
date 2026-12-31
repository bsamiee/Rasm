import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-nested-backdrop-filter', {
    accept: {
        'backdrop-filter isolated on ::before pseudo-element': '.shell { &::before { backdrop-filter: blur(8px); } .inner { backdrop-filter: blur(4px); } }',
        'custom property --opacity in transition': '.panel { transition: --opacity 200ms; .chip { backdrop-filter: blur(6px); } }',
        'opacity 100% does not create a backdrop root': '.panel { opacity: 100%; .chip { backdrop-filter: blur(6px); } }',
        'will-change transform does not create a backdrop root': '.panel { will-change: transform; .chip { backdrop-filter: blur(6px); } }',
        'paint containment does not create a backdrop root': '.panel { contain: paint; .chip { backdrop-filter: blur(6px); } }',
        'adjacent sibling nested outside the backdrop root': '.panel { opacity: .9; & + .chip { backdrop-filter: blur(6px); } }',
    },
    reject: {
        'nested backdrop-filter inside refined opacity ancestor': { code: '.panel { opacity: .9; &:hover { .chip { «backdrop-filter: blur(6px);» } } }', messages: /ancestor's "opacity" isolates/v },
        'nested backdrop-filter inside contextual & ancestor': { code: '.panel { opacity: .9; .host & > .chip { «backdrop-filter: blur(6px);» } }' },
        'nested backdrop-filter inside expanded selector list ancestor': { code: '.panel, .drawer { opacity: .9; & > .chip { «backdrop-filter: blur(6px);» } }' },
        'nested backdrop-filter inside will-change: opacity ancestor': { code: '.panel { will-change: opacity; .chip { «backdrop-filter: blur(6px);» } }', messages: /ancestor's "will-change" isolates/v },
        'nested backdrop-filter inside mask ancestor': { code: '.panel { mask: linear-gradient(black, transparent); .chip { «backdrop-filter: blur(6px);» } }', messages: /ancestor's "mask" isolates/v },
    },
});

testRule('no-out-of-gamut-colors', {
    accept: {
        'a color inside sRGB': '.a { color: oklch(60% 0.1 200deg); }',
        'a color past sRGB by less than a screen shows': '.a { color: oklch(88.2% 0.059 254.128); }',
        'white at zero chroma': '.a { color: oklch(100% 0 0deg); }',
        'a wide color under a P3 query': '@media (color-gamut: p3) { .a { color: oklch(70% 0.25 150deg); } }',
        'a color past P3 under a Rec. 2020 query': '@media (color-gamut: rec2020) { .a { color: oklch(70% 0.4 150deg); } }',
        'a wide color where every branch of a query names P3': '@media screen and (color-gamut: p3), ((width > 1px) and (color-gamut: rec2020)) { .a { color: oklch(70% 0.25 150deg); } }',
        'a wide color under a custom query for P3': '@custom-media --wide (color-gamut: p3); @media (--wide) { .a { color: oklch(70% 0.25 150deg); } }',
        'a wide color in the P3 branch of if()': '.a { color: if(media(color-gamut: p3): oklch(70% 0.25 150deg); else: oklch(70% 0.19 150deg)); }',
        'a relative color over a custom property': '.a { color: oklch(from var(--accent) l 0.4 h); }',
        'a wide color a mix brings back inside': '.a { color: color-mix(in oklch, oklch(70% 0.25 150deg) 5%, oklch(70% 0 0deg)); }',
        'a color function written in a url': '.a { background: url("data:image/svg+xml,oklch(70% 0.4 150deg)"); }',
    },
    reject: {
        'a color past sRGB': { code: '.a { color: «oklch(70% 0.25 150deg)»; }', messages: /"oklch\(70% 0\.25 150deg\)"/v },
        'a wide color nested in light-dark() and a gradient': { code: '.a { background: linear-gradient(light-dark(«oklch(70% 0.25 150deg)», oklch(20% 0 0deg)), red); }' },
        'a wide color in a custom property': { code: ':root { --accent: «color(display-p3 0 1 0)»; }' },
        'a color past P3 under a P3 query': { code: '@media (color-gamut: p3) { .a { color: «oklch(70% 0.4 150deg)»; } }' },
        'a wide color where the query excludes P3': { code: '@media not (color-gamut: p3) { .a { color: «oklch(70% 0.25 150deg)»; } } @media not screen and (color-gamut: p3) { .b { color: «oklch(70% 0.25 150deg)»; } }' },
        'a wide color where one branch of a query lacks P3': { code: '@media (color-gamut: p3), print { .a { color: «oklch(70% 0.25 150deg)»; } } @media (color-gamut: p3) or (width > 1px) { .b { color: «oklch(70% 0.25 150deg)»; } }' },
        'a wide color under custom queries that name each other': { code: '@custom-media --a (--b); @custom-media --b (--a); @media (--a) { .a { color: «oklch(70% 0.25 150deg)»; } }' },
        'a wide color in the other branch of if()': { code: '.a { color: if(media(color-gamut: p3): oklch(70% 0.25 150deg); else: «oklch(70% 0.25 150deg)»); }' },
        'a wide color under a query for sRGB': { code: '@media (color-gamut: srgb) { .a { color: «oklch(70% 0.25 150deg)»; } }' },
    },
});
