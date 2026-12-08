import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import patches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import { fork } from 'css-tree';
import { Record } from 'effect';
import { parse, type Root } from 'postcss';
import stylelint, { type Config, type PostcssResult, type Rule } from 'stylelint';
import recess from 'stylelint-config-recess-order/groups';

// --- [CONSTANTS] -----------------------------------------------------------------------

const vendorPrefix = '/^-(?!-)/';

// --- [GRAMMAR] -------------------------------------------------------------------------

const { lexer } = fork(patches.next);
const named = (type: string, kind: 'Keyword' | 'Type') => [lexer.getType(type)?.syntax].flatMap((syntax) => (syntax?.type === 'Group' ? syntax.terms : [])).flatMap((term) => (term.type === kind ? [term.name] : []));
const systemColors = named('system-color', 'Keyword').join('|');
const easings = named('easing-function', 'Type')
    .flatMap((type) => named(type, 'Keyword'))
    .join('|');
const colorFunctions = named('color-function', 'Type')
    .map((name) => name.replace('()', ''))
    .filter((name) => name !== 'oklch')
    .join('|');

// --- [SHEETS] --------------------------------------------------------------------------

const isolated = (root: Root) => root.some((node) => node.type === 'rule' && node.selectors.some((selector) => /^:host\b/iu.test(selector)));
const top = execFileSync('git', ['rev-parse', '--show-toplevel'], { cwd: import.meta.dirname, encoding: 'utf-8' }).trim();
const listed = (flags: readonly string[]) =>
    execFileSync('git', ['ls-files', '-z', ...flags, '--', '*.css'], { cwd: top, encoding: 'utf-8' })
        .split('\0')
        .filter(Boolean);
const deleted = new Set(listed(['--deleted']));
const sheets = listed(['--cached', '--others', '--exclude-standard'])
    .filter((file) => !deleted.has(file))
    .map((file) => {
        const at = join(top, file);
        const root = parse(readFileSync(at, 'utf-8'));
        const imports = root.nodes.flatMap((node) => (node.type === 'atrule' && /^import$/iu.test(node.name) ? [resolve(dirname(at), node.params.replaceAll(/^['"]|['"].*$/gu, ''))] : []));
        return {
            at,
            imports,
            owner: isolated(root) ? at : findPackageJSON(pathToFileURL(at)),
            tokens:
                root.some((node) => node.type === 'atrule' && /^layer$/iu.test(node.name) && node.params.trim() === 'tokens' && (node.nodes?.length ?? 0) > 0) &&
                root.every((node) => node.type === 'comment' || (node.type === 'atrule' && /^layer$/iu.test(node.name) && (node.nodes === undefined || node.params.trim() === 'tokens'))),
        };
    });
const overrides = sheets.map(({ at, imports, owner, tokens }) => ({
    files: [at],
    referenceFiles: sheets.filter((other) => other.owner === owner || imports.includes(other.at) || other.imports.includes(at)).map((other) => other.at),
    ...(tokens ? { rules: { 'projectwallace/no-unused-custom-properties': null } } : {}),
}));

// --- [GATES] ---------------------------------------------------------------------------

const gates = Record.mapEntries(
    {
        'declaration-property-unit-disallowed-list': { applies: (root: Root) => !isolated(root), settings: { '/^(font|font-size|line-height)$/i': ['px'] } },
        'rule-nesting-at-rule-required-list': { applies: (root: Root, result: PostcssResult) => [root, ...result.stylelint.referenceRoots].some((sheet) => sheet.some((node) => node.type === 'atrule' && /^layer$/iu.test(node.name))), settings: ['layer'] },
    } satisfies Record.ReadonlyRecord<string, { applies: (root: Root, result: PostcssResult) => boolean; settings: unknown }>,
    (gate, ruleName) => [`rasm/document-${ruleName}`, { ...gate, ruleName }],
);

// --- [STYLELINT] -----------------------------------------------------------------------

export default {
    extends: ['stylelint-config-standard', '@projectwallace/stylelint-plugin/configs/correctness'],
    plugins: [
        'stylelint-use-nesting',
        'stylelint-order',
        'stylelint-declaration-block-no-ignored-properties',
        'stylelint-plugin-defensive-css',
        ...Record.collect(gates, (name, { ruleName, applies }) =>
            stylelint.createPlugin(
                name,
                Object.assign(
                    (settings: unknown): ReturnType<Rule> =>
                        (root, result) =>
                            applies(root, result)
                                ? stylelint.utils.checkAgainstRule({ ruleName, ruleSettings: settings, root, result }, (warning) =>
                                      stylelint.utils.report({ ruleName: name, result, message: warning.text.replace(` (${ruleName})`, ''), node: warning.node, start: { line: warning.line, column: warning.column }, end: { line: warning.endLine ?? warning.line, column: warning.endColumn ?? warning.column } }),
                                  )
                                : undefined,
                    { ruleName: name, messages: {} },
                ),
            ),
        ),
    ],
    ignoreDisables: true,
    ignoreFiles: [join(top, '.artifacts/**'), join(top, '.cache/**'), join(top, 'assets/**'), join(top, '**/dist/**')],
    languageOptions: { directionality: { block: 'top-to-bottom', inline: 'left-to-right' } },
    overrides,
    rules: {
        'alpha-value-notation': 'number',
        'at-rule-property-required-list': { 'font-face': ['font-family', 'src'] },
        'color-named': 'never',
        'color-no-hex': true,
        'comment-pattern': String.raw`^--- \[[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*\](?: -+(?<=^.{84}))?$`,
        'csstools/use-nesting': 'always',
        'declaration-property-value-disallowed-list': { '/^transition/': [/(?<![\w-])all(?![\w-])/u], '/^(?!--)/': [/(?:^|[\s(,])-(?!-)[a-z]+-/iu] },
        'defensive-css/no-accidental-hover': true,
        'defensive-css/no-list-style-none': true,
        'defensive-css/no-unsafe-clamp-font-size': true,
        'defensive-css/no-unsafe-will-change': true,
        'defensive-css/require-dynamic-viewport-height': [true, { fix: true }],
        'defensive-css/require-focus-visible': true,
        'defensive-css/require-forced-colors-focus': true,
        'defensive-css/require-grid-minmax': [true, { fix: true }],
        'defensive-css/require-overscroll-behavior': true,
        'font-weight-notation': ['numeric', { ignore: ['relative'] }],
        'function-disallowed-list': [`/^(?:${colorFunctions}|device-cmyk)$/i`],
        'function-linear-gradient-no-nonstandard-direction': true,
        'function-no-unknown': true,
        'function-url-no-scheme-relative': true,
        'function-url-scheme-allowed-list': ['data'],
        'import-notation': 'string',
        'keyframe-selector-notation': 'percentage',
        'max-nesting-depth': [3, { ignore: ['blockless-at-rules'], ignoreAtRules: ['starting-style'] }],
        'media-feature-name-disallowed-list': ['/^(min-|max-)?device-(width|height|aspect-ratio)$/i', vendorPrefix],
        'no-descending-specificity': null,
        'no-unknown-animations': true,
        'no-unknown-custom-media': true,
        'no-unknown-custom-properties': null,
        'order/order': ['custom-properties', 'declarations', 'rules', 'at-rules'],
        'order/properties-order': [recess, { unspecified: 'bottomAlphabetical' }],
        'plugin/declaration-block-no-ignored-properties': true,
        'projectwallace/no-anonymous-layers': true,
        'projectwallace/no-atrule-browserhacks': true,
        'projectwallace/no-duplicate-custom-properties': null,
        'projectwallace/no-duplicate-data-urls': true,
        'projectwallace/no-property-browserhacks': true,
        'projectwallace/no-value-browserhacks': true,
        'property-disallowed-list': [vendorPrefix],
        'property-layout-mappings': 'flow-relative',
        'relative-selector-nesting-notation': 'implicit',
        'selector-class-pattern': '^(?:[a-z][a-z0-9]*(?:-[a-z0-9]+)*|textLayer)$',
        'selector-disallowed-list': [String.raw`/\.react-aria-/`],
        'selector-pseudo-class-disallowed-list': [vendorPrefix],
        'selector-pseudo-element-disallowed-list': [vendorPrefix],
        'time-min-milliseconds': [50, { ignore: ['delay'] }],
        'unit-layout-mappings': 'flow-relative',
        'unit-no-unknown': true,
        'value-keyword-case': ['lower', { ignoreKeywords: [`/^(?:${systemColors});?$/i`] }],
        'value-keyword-layout-mappings': 'flow-relative',
        'value-type-custom-property-required-list': [['color', 'easing-function'], { ignoreValues: ['transparent', 'currentcolor', `/^(?:${systemColors}|${easings})$/i`] }],
        ...Record.map(gates, ({ settings }) => settings),
    },
} satisfies Config;
