import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import patches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import wallace from '@projectwallace/stylelint-plugin';
import type { Theme } from '@rasm/web-ui/theme';
import { type DSNode, fork } from 'css-tree';
import { Array, Match, Result, Schema, String } from 'effect';
import type { Config } from 'stylelint';
import recess from 'stylelint-config-recess-order/groups';
import defensive from 'stylelint-plugin-defensive-css';
import taraz from 'stylelint-taraz';
import { themeReference } from 'stylelint-taraz/theme-loader';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VENDOR_PREFIX = /^-(?!-)/v;
const TOP = dirname(import.meta.dirname);
const UI_PACKAGE = '@rasm/web-ui';
const DEFAULT_THEME_FILE = fileURLToPath(import.meta.resolve(`${UI_PACKAGE}/theme`));
const IGNORED = ['**/dist/**', 'tests/benchmarks/typescript/stylelint/fixtures/**'];

// --- [MODELS] --------------------------------------------------------------------------

const Dependencies = Schema.optionalKey(Schema.Record(Schema.String, Schema.String));
const decodeManifest = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ name: Schema.optionalKey(Schema.String), dependencies: Dependencies, devDependencies: Dependencies, peerDependencies: Dependencies })));

// --- [GRAMMAR] -------------------------------------------------------------------------

const { lexer } = fork(patches.next);

const leaves = (node: DSNode): readonly DSNode[] =>
    Match.value(node).pipe(
        Match.discriminators('type')({ Group: ({ terms }) => terms.flatMap(leaves), Multiplier: ({ term }) => leaves(term), Type: ({ name }) => (name.endsWith('()') ? [node] : Array.fromNullishOr(lexer.getType(name)?.syntax).flatMap(leaves)) }),
        Match.orElse(() => [node]),
    );

const grammar = (name: string) => leaves({ type: 'Type', name, opts: null });
const keywords = (name: string) =>
    grammar(name)
        .flatMap((node) => (node.type === 'Keyword' ? [RegExp.escape(node.name)] : []))
        .join('|');
const systemColors = keywords('system-color');
const easings = keywords('easing-function');
const colorFunctions = grammar('color-function')
    .flatMap((node) => (node.type === 'Type' && node.name !== 'oklch()' && node.name !== 'alpha()' ? [RegExp.escape(node.name.slice(0, -2))] : []))
    .join('|');

// --- [SHEETS] --------------------------------------------------------------------------

const themeAt = <M>(file: string, pick: (module: M) => Theme) => themeReference(file, (target) => import(pathToFileURL(target).href).then((module: M) => Result.getOrThrow(pick(module).toCss())));
const defaultTheme = themeAt(DEFAULT_THEME_FILE, (module: { readonly Theme: typeof Theme }) => module.Theme.default);
const sheets = execFileSync('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard', '--deduplicate', '--', ':(glob)**/*.css', ...IGNORED.map((glob) => `:(exclude,glob)${glob}`)], { cwd: TOP, encoding: 'utf-8' })
    .split('\0')
    .filter(String.isNonEmpty)
    .map((file) => join(TOP, file))
    .filter(existsSync);

const overrides = [...Map.groupBy(sheets, (file) => findPackageJSON(pathToFileURL(file)))].flatMap(([manifest = join(TOP, 'package.json'), files]) => {
    const config = join(dirname(manifest), 'theme.config.ts');
    const { name, dependencies = {}, devDependencies = {}, peerDependencies = {} } = decodeManifest(readFileSync(manifest, 'utf-8'));
    const uiThemes = name === UI_PACKAGE || [dependencies, devDependencies, peerDependencies].some((declared) => Object.hasOwn(declared, UI_PACKAGE)) ? [defaultTheme] : [];
    const themes = existsSync(config) ? [themeAt(config, (module: { readonly default: Theme }) => module.default)] : uiThemes;
    return files.map((file) => ({ files: file, referenceFiles: [...files.filter((peer) => peer !== file), ...themes] }));
});

// --- [STYLELINT] -----------------------------------------------------------------------

const stylelintConfig: Config = {
    extends: ['stylelint-config-standard', '@double-great/stylelint-a11y/strict', taraz],
    plugins: [...defensive, ...wallace, 'stylelint-order', 'stylelint-declaration-block-no-ignored-properties', 'stylelint-high-performance-animation', 'stylelint-gamut', '@mrhenry/stylelint-mrhenry-attribute-selector-no-unknown', '@csstools/stylelint-no-invalid-at-import-rules-when-bundling'],
    ignoreDisables: true,
    ignoreFiles: IGNORED.map((glob) => join(TOP, glob)),
    languageOptions: { ...taraz.languageOptions, directionality: { block: 'top-to-bottom', inline: 'left-to-right' } },
    overrides,
    rules: {
        ...Object.fromEntries([...defensive, ...wallace].flatMap((plugin) => ('ruleName' in plugin && !/\/m(?:ax|in)-/v.test(plugin.ruleName) ? [[plugin.ruleName, true]] : []))),
        '@csstools/stylelint-no-invalid-at-import-rules-when-bundling': true,
        '@mrhenry/stylelint-mrhenry-attribute-selector-no-unknown': true,
        'a11y/content-property-no-static-value': null,
        'a11y/line-height-is-vertical-rhythmed': null,
        'a11y/media-prefers-color-scheme': null,
        'a11y/media-prefers-reduced-motion': null,
        'a11y/no-display-none': null,
        'a11y/selector-pseudo-class-focus': null,
        'alpha-value-notation': 'number',
        'at-rule-property-required-list': { 'font-face': ['font-family', 'src'] },
        'custom-property-pattern': /^[a-z][0-9a-z]*(?:-(?:-\d+|[0-9a-z]+))*$/v,
        'declaration-property-value-disallowed-list': { '/^transition(?:-property)?$/i': [/(?<![\w\-])all(?![\w\-])/iv] },
        'defensive-css/no-fixed-sizes': null,
        'defensive-css/no-mixed-vendor-prefixes': null,
        'defensive-css/no-user-select-none': null,
        'defensive-css/require-at-layer': null,
        'defensive-css/require-background-repeat': null,
        'defensive-css/require-custom-property-fallback': null,
        'defensive-css/require-dynamic-viewport-height': [true, { severity: 'error' }],
        'defensive-css/require-flex-wrap': null,
        'defensive-css/require-grid-minmax': null,
        'defensive-css/require-named-grid-lines': null,
        'defensive-css/require-prefers-reduced-motion': null,
        'defensive-css/require-pure-selectors': null,
        'defensive-css/require-scrollbar-gutter': null,
        'display-notation': 'short',
        'font-weight-notation': ['numeric', { ignore: ['relative'] }],
        'function-disallowed-list': [VENDOR_PREFIX, new RegExp(`^(?:${colorFunctions}|device-cmyk)$`, 'iu')],
        'function-no-unknown': true,
        'function-url-no-scheme-relative': true,
        'function-url-scheme-allowed-list': ['data'],
        'gamut/color-no-out-gamut-range': true,
        'import-notation': 'string',
        'keyframe-selector-notation': 'percentage',
        'media-feature-name-disallowed-list': [/^(?:max-|min-)?device-(?:aspect-ratio|height|width)$/iv, VENDOR_PREFIX],
        'media-feature-name-no-vendor-prefix': null,
        'no-descending-specificity': null,
        'no-unknown-animations': true,
        'number-max-precision': null,
        'order/properties-order': [recess, { unspecified: 'bottomAlphabetical' }],
        'plugin/declaration-block-no-ignored-properties': true,
        'plugin/no-low-performance-animation-properties': [true, { ignore: 'paint-properties', ignoreProperties: ['display'] }],
        'projectwallace/no-duplicate-anchor-names': null,
        'projectwallace/no-duplicate-container-names': null,
        'projectwallace/no-duplicate-custom-properties': null,
        'projectwallace/no-duplicate-keyframes': null,
        'projectwallace/no-duplicate-registered-properties': null,
        'projectwallace/no-invalid-property-registration': null,
        'projectwallace/no-invalid-z-index': null,
        'projectwallace/no-property-shorthand': null,
        'projectwallace/no-pseudo-elements-in-is-where': null,
        'property-disallowed-list': [VENDOR_PREFIX],
        'property-layout-mappings': 'flow-relative',
        'property-no-vendor-prefix': null,
        'relative-selector-nesting-notation': 'implicit',
        'selector-class-pattern': null,
        'selector-no-vendor-prefix': null,
        'selector-pseudo-class-disallowed-list': [VENDOR_PREFIX],
        'selector-pseudo-element-disallowed-list': [VENDOR_PREFIX],
        'unit-layout-mappings': 'flow-relative',
        'unit-no-unknown': true,
        'value-keyword-case': ['lower', { ignoreKeywords: [new RegExp(`^(?:${systemColors});?$`, 'iu')] }],
        'value-keyword-layout-mappings': 'flow-relative',
        'value-type-custom-property-required-list': [['color', 'easing-function'], { ignoreValues: ['transparent', 'currentcolor', new RegExp(`^(?:${systemColors}|${easings})$`, 'iu')] }],
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default stylelintConfig;
