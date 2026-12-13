import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/grid-minmax';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME, computeEditInfo: true });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { axes: ['columns'] }] }, { config: [true, { axes: ['columns', 'rows'], ignoreSelectors: ['.legacy', String.raw`/^\.raw-/`] }] }],
    reject: [{ config: false }, { config: 'always' }, { config: [true, 'not-an-object'] }, { config: [true, { axes: ['diagonal'] }] }, { config: [true, { ignoreSelectors: ['/[unclosed/'] }] }, { config: [true, { unknownOption: true }] }],
});

testRule({
    description: 'enforces minmax() around flex tracks and bounded auto-repeat',
    config: true,
    accept: [
        { description: 'bounded minmax and fit-content', code: '.grid { grid-template-columns: minmax(0, 1fr) fit-content(1fr); }' },
        { description: 'named grid line containing fr', code: '.grid { grid-template-columns: [col-1fr] minmax(0, 1fr); }' },
        { description: 'auto-fit with min(100%, ...)', code: '.grid { grid-template-columns: repeat(auto-fit, minmax(min(100%, 240px), 1fr)); }' },
        { description: 'runtime-dependent length-percentage', code: '.a{grid-template-columns: repeat(auto-fit, minmax(calc(200px + 10%), 1fr));}' },
        { description: 'subgrid value', code: '.grid { grid-template-columns: subgrid; }' },
        { description: 'flex dimension inside a custom function argument', code: '.grid { grid-template-columns: --tracks(1fr); }' },
    ],
    reject: [
        {
            description: 'bare 1fr track with computeEditInfo',
            code: '.grid { grid-template-columns: 1fr; }',
            fixed: '.grid { grid-template-columns: minmax(0, 1fr); }',
            message: `Unexpected track size "1fr" outside minmax(). Use "minmax(0, 1fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
            line: 1,
            column: 32,
            endLine: 1,
            endColumn: 35,
            fix: { range: [31, 34], text: 'minmax(0, 1fr)' },
        },
        {
            description: 'multiple bare fr tracks produce exact per-warning EditInfo spans',
            code: '.grid { grid-template-columns: 1fr 2fr; }',
            fixed: '.grid { grid-template-columns: minmax(0, 1fr) minmax(0, 2fr); }',
            warnings: [
                {
                    message: `Unexpected track size "1fr" outside minmax(). Use "minmax(0, 1fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
                    line: 1,
                    column: 32,
                    endLine: 1,
                    endColumn: 35,
                    fix: { range: [31, 34], text: 'minmax(0, 1fr)' },
                },
                {
                    message: `Unexpected track size "2fr" outside minmax(). Use "minmax(0, 2fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
                    line: 1,
                    column: 36,
                    endLine: 1,
                    endColumn: 39,
                },
            ],
        },
        {
            description: 'bare fr inside repeat() and Chrome 158 if()',
            code: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, 1fr); else: minmax(0, 1fr)); }',
            fixed: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, minmax(0, 1fr)); else: minmax(0, 1fr)); }',
            message: `Unexpected track size "1fr" outside minmax(). Use "minmax(0, 1fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
            line: 1,
            column: 64,
            endLine: 1,
            endColumn: 67,
            fix: { range: [63, 66], text: 'minmax(0, 1fr)' },
        },
        {
            description: 'bare fr in grid-template shorthand',
            code: '.grid { grid-template: 1fr / minmax(0, 1fr); }',
            fixed: '.grid { grid-template: minmax(0, 1fr) / minmax(0, 1fr); }',
            message: `Unexpected track size "1fr" outside minmax(). Use "minmax(0, 1fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
            line: 1,
            column: 24,
            endLine: 1,
            endColumn: 27,
            fix: { range: [23, 26], text: 'minmax(0, 1fr)' },
        },
        {
            description: 'fixes both shorthand axes in source order',
            code: '.grid { grid-template: 1fr / 2fr; }',
            fixed: '.grid { grid-template: minmax(0, 1fr) / minmax(0, 2fr); }',
            warnings: [
                {
                    message: `Unexpected track size "1fr" outside minmax(). Use "minmax(0, 1fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
                    line: 1,
                    column: 24,
                    endLine: 1,
                    endColumn: 27,
                    fix: { range: [23, 26], text: 'minmax(0, 1fr)' },
                },
                {
                    message: `Unexpected track size "2fr" outside minmax(). Use "minmax(0, 2fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
                    line: 1,
                    column: 30,
                    endLine: 1,
                    endColumn: 33,
                },
            ],
        },
        {
            description: 'unbounded fixed minimum inside auto-fill repeat',
            code: '.grid { grid-template-columns: repeat(auto-fill, minmax(240px, 1fr)); }',
            fixed: '.grid { grid-template-columns: repeat(auto-fill, minmax(min(100%, 240px), 1fr)); }',
            message: `Unexpected fixed minimum in "minmax(240px, 1fr)" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow (${RULE_NAME})`,
            line: 1,
            column: 50,
            endLine: 1,
            endColumn: 68,
        },
        {
            description: 'unbounded fixed minimum inside auto-fit repeat',
            code: '.grid { grid-template-columns: repeat(auto-fit, minmax(20rem, 1fr)); }',
            fixed: '.grid { grid-template-columns: repeat(auto-fit, minmax(min(100%, 20rem), 1fr)); }',
            message: `Unexpected fixed minimum in "minmax(20rem, 1fr)" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow (${RULE_NAME})`,
            line: 1,
            column: 49,
            endLine: 1,
            endColumn: 67,
        },
        {
            description: 'bounds only the fixed fallback of a variable minimum',
            code: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, 240px), 1fr));}',
            fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, min(100%, 240px)), 1fr));}',
            message: `Unexpected fixed minimum in "240px" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow (${RULE_NAME})`,
            line: 1,
            column: 64,
            endLine: 1,
            endColumn: 69,
            fix: { range: [63, 68], text: 'min(100%, 240px)' },
        },
        {
            description: 'bounds only the fixed minimum in an if() branch',
            code: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): 240px; else: 20%), 1fr));}',
            fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): min(100%, 240px); else: 20%), 1fr));}',
            message: `Unexpected fixed minimum in "240px" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow (${RULE_NAME})`,
            line: 1,
            column: 66,
            endLine: 1,
            endColumn: 71,
            fix: { range: [65, 70], text: 'min(100%, 240px)' },
        },
        {
            description: 'bounds an evaluable length and preserves its formula',
            code: '.a{grid-template-columns: repeat(auto-fit, minmax(calc(250px + 2px), 1fr));}',
            fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(min(100%, calc(250px + 2px)), 1fr));}',
            message: `Unexpected fixed minimum in "minmax(calc(250px + 2px), 1fr)" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow (${RULE_NAME})`,
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 74,
            fix: { range: [50, 66], text: 'min(100%, calc(250px + 2px)' },
        },
    ],
});

testRule({
    description: 'respects axes and ignoreSelectors options including grid-template shorthand',
    config: [true, { axes: ['columns'], ignoreSelectors: ['.legacy'] }],
    accept: [
        { description: 'row track ignored when axes only includes columns', code: '.grid { grid-auto-rows: 1fr; }' },
        { description: 'grid-template row track before slash ignored when axes only includes columns', code: '.grid { grid-template: 1fr / minmax(0, 1fr); }' },
        { description: 'shorthand fallback retains the row exclusion', code: '.grid { grid-template: var(--tracks, 1fr / minmax(0, 1fr)); }' },
        { description: 'selector matched by ignoreSelectors', code: '.legacy { grid-template-columns: 1fr; }' },
    ],
    reject: [
        {
            description: 'column track still flagged',
            code: '.grid { grid-template-columns: 1fr; }',
            fixed: '.grid { grid-template-columns: minmax(0, 1fr); }',
            message: `Unexpected track size "1fr" outside minmax(). Use "minmax(0, 1fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
            line: 1,
            column: 32,
            endLine: 1,
            endColumn: 35,
            fix: { range: [31, 34], text: 'minmax(0, 1fr)' },
        },
        {
            description: 'grid-template column track after slash still flagged',
            code: '.grid { grid-template: 1fr / 2fr; }',
            fixed: '.grid { grid-template: 1fr / minmax(0, 2fr); }',
            message: `Unexpected track size "2fr" outside minmax(). Use "minmax(0, 2fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
            line: 1,
            column: 30,
            endLine: 1,
            endColumn: 33,
            fix: { range: [29, 32], text: 'minmax(0, 2fr)' },
        },
        {
            description: 'follows the column axis inside each shorthand branch',
            code: '.grid { grid-template: if(style(--dense: 1): 1fr / 2fr; else: 3fr / 4fr); }',
            fixed: '.grid { grid-template: if(style(--dense: 1): 1fr / minmax(0, 2fr); else: 3fr / minmax(0, 4fr)); }',
            warnings: [
                {
                    message: `Unexpected track size "2fr" outside minmax(). Use "minmax(0, 2fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
                    line: 1,
                    column: 52,
                    endLine: 1,
                    endColumn: 55,
                    fix: { range: [51, 54], text: 'minmax(0, 2fr)' },
                },
                {
                    message: `Unexpected track size "4fr" outside minmax(). Use "minmax(0, 4fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
                    line: 1,
                    column: 69,
                    endLine: 1,
                    endColumn: 72,
                },
            ],
        },
        {
            description: 'follows the column axis inside a shorthand fallback',
            code: '.grid { grid-template: var(--tracks, 1fr / 2fr); }',
            fixed: '.grid { grid-template: var(--tracks, 1fr / minmax(0, 2fr)); }',
            message: `Unexpected track size "2fr" outside minmax(). Use "minmax(0, 2fr)" to prevent intrinsic min-content overflow (${RULE_NAME})`,
            line: 1,
            column: 44,
            endLine: 1,
            endColumn: 47,
            fix: { range: [43, 46], text: 'minmax(0, 2fr)' },
        },
    ],
});
