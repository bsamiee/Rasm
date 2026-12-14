import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('grid-minmax', {
    accept: {
        'bounded minmax and fit-content': '.grid { grid-template-columns: minmax(0, 1fr) fit-content(1fr); }',
        'named grid line containing fr': '.grid { grid-template-columns: [col-1fr] minmax(0, 1fr); }',
        'auto-fit with min(100%, ...)': '.grid { grid-template-columns: repeat(auto-fit, minmax(min(100%, 240px), 1fr)); }',
        'runtime-dependent length-percentage': '.a{grid-template-columns: repeat(auto-fit, minmax(calc(200px + 10%), 1fr));}',
        'flex dimension inside a custom function argument': '.grid { grid-template-columns: --tracks(1fr); }',
    },
    reject: {
        'multiple bare fr tracks produce exact per-warning EditInfo spans': {
            code: '.grid { grid-template-columns: «1fr» «2fr»; }',
            text: ['Unexpected track size "1fr" outside minmax(). Use "minmax(0, 1fr)" to prevent intrinsic min-content overflow', 'Unexpected track size "2fr" outside minmax(). Use "minmax(0, 2fr)" to prevent intrinsic min-content overflow'],
            fixed: '.grid { grid-template-columns: minmax(0, 1fr) minmax(0, 2fr); }',
        },
        'bare fr inside repeat() and Chrome 158 if()': { code: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, «1fr»); else: minmax(0, 1fr)); }', fixed: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, minmax(0, 1fr)); else: minmax(0, 1fr)); }' },
        'fixes both shorthand axes in source order': { code: '.grid { grid-template: «1fr» / «2fr»; }', fixed: '.grid { grid-template: minmax(0, 1fr) / minmax(0, 2fr); }' },
        'unbounded fixed minimum inside auto-fill repeat': {
            code: '.grid { grid-template-columns: repeat(auto-fill, «minmax(240px, 1fr)»); }',
            text: 'Unexpected fixed minimum in "minmax(240px, 1fr)" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow',
            fixed: '.grid { grid-template-columns: repeat(auto-fill, minmax(min(100%, 240px), 1fr)); }',
        },
        'bounds only the fixed fallback of a variable minimum': { code: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, «240px»), 1fr));}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, min(100%, 240px)), 1fr));}' },
        'bounds only the fixed minimum in an if() branch': { code: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): «240px»; else: 20%), 1fr));}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): min(100%, 240px); else: 20%), 1fr));}' },
        'bounds an evaluable length and preserves its formula': { code: '.a{grid-template-columns: repeat(auto-fit, «minmax(calc(250px + 2px), 1fr)»);}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(min(100%, calc(250px + 2px)), 1fr));}' },
    },
});

testRule('grid-minmax', {
    setting: [true, { axes: ['columns'], ignoreSelectors: ['.legacy'] }],
    accept: {
        'row track ignored when axes only includes columns': '.grid { grid-auto-rows: 1fr; }',
        'shorthand fallback retains the row exclusion': '.grid { grid-template: var(--tracks, 1fr / minmax(0, 1fr)); }',
        'selector matched by ignoreSelectors': '.legacy { grid-template-columns: 1fr; }',
    },
    reject: {
        'follows the column axis inside each shorthand branch': { code: '.grid { grid-template: if(style(--dense: 1): 1fr / «2fr»; else: 3fr / «4fr»); }', fixed: '.grid { grid-template: if(style(--dense: 1): 1fr / minmax(0, 2fr); else: 3fr / minmax(0, 4fr)); }' },
        'follows the column axis inside a shorthand fallback': { code: '.grid { grid-template: var(--tracks, 1fr / «2fr»); }', fixed: '.grid { grid-template: var(--tracks, 1fr / minmax(0, 2fr)); }' },
    },
});
