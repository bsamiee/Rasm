import { existsSync, globSync, readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, matchesGlob } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import patches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import type { Theme } from '@rasm/web-ui/theme';
import { type DSNode, fork } from 'css-tree';
import { Array, Match, Option, Result, Schema } from 'effect';
import type { Config } from 'stylelint';
import recess from 'stylelint-config-recess-order/groups';
import taraz from 'stylelint-taraz';
import { themeReference } from 'stylelint-taraz/theme-loader';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VENDOR_PREFIX = /^-(?!-)/u;
const TOP = dirname(import.meta.dirname);
const DEFAULT_THEME_FILE = fileURLToPath(import.meta.resolve('@rasm/web-ui/theme'));
const IGNORE_FILES = [join(TOP, 'docs/research/**'), join(TOP, '**/dist/**'), join(TOP, 'tests/benchmarks/typescript/stylelint/fixtures/**')];
const PRUNED_DIRS = new Set(['node_modules', '.git', '.cache', '.artifacts', '.nx', '.venv', 'assets', 'dist', 'target', '.build', '.tmp', 'DerivedData', 'TestResults']);

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        devDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        peerDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
    }),
);
const decodeManifest = Schema.decodeOption(Manifest);
const EMPTY_MANIFEST: typeof Manifest.Type = {};

// --- [GRAMMAR] -------------------------------------------------------------------------

const { lexer } = fork(patches.next);

const leaves = (node: DSNode): readonly DSNode[] =>
    Match.value(node).pipe(
        Match.discriminators('type')({
            Group: ({ terms }) => terms.flatMap(leaves),
            Multiplier: ({ term }) => leaves(term),
            Type: ({ name }) => (name.endsWith('()') ? [node] : Array.fromNullishOr(lexer.getType(name)?.syntax).flatMap(leaves)),
        }),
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

const manifestOf = (file: string) => findPackageJSON(pathToFileURL(file)) ?? file;
const readManifest = (file: string) =>
    Result.try(() => readFileSync(file, 'utf-8')).pipe(
        Result.getSuccess,
        Option.flatMap(decodeManifest),
        Option.getOrElse(() => EMPTY_MANIFEST),
    );
const uiPackage = readManifest(manifestOf(DEFAULT_THEME_FILE)).name ?? '';
const themeAt = <M>(file: string, pick: (module: M) => Theme) => themeReference(file, (target) => import(pathToFileURL(target).href).then((module: M) => Result.getOrThrow(pick(module).toCss())));
const defaultTheme = themeAt(DEFAULT_THEME_FILE, (module: { readonly Theme: typeof Theme }) => module.Theme.default);

const sheets = globSync('**/*.css', {
    cwd: TOP,
    exclude: (path) => PRUNED_DIRS.has(path.slice(path.lastIndexOf('/') + 1)) || path === 'docs/research' || path === 'tests/benchmarks/typescript/stylelint/fixtures',
})
    .sort()
    .map((file) => join(TOP, file))
    .filter((file) => !IGNORE_FILES.some((glob) => matchesGlob(file, glob)));

const overrides = [...Map.groupBy(sheets, manifestOf)].flatMap(([owner, files]) => {
    const config = join(dirname(owner), 'theme.config.ts');
    const { name, dependencies, devDependencies, peerDependencies } = owner === files[0] ? EMPTY_MANIFEST : readManifest(owner);
    const usesUi = uiPackage !== '' && (name === uiPackage || [dependencies, devDependencies, peerDependencies].some((deps) => deps !== undefined && Object.hasOwn(deps, uiPackage)));
    const defaults = usesUi ? [defaultTheme] : [];
    const themes = existsSync(config) ? [themeAt(config, (module: { readonly default: Theme }) => module.default)] : defaults;
    return files.map((file) => ({ files: file, referenceFiles: [...files.filter((peer) => peer !== file), ...themes] }));
});

// --- [STYLELINT] -----------------------------------------------------------------------

const stylelintConfig: Config = {
    extends: ['stylelint-config-standard', '@projectwallace/stylelint-plugin/configs/correctness', taraz],
    plugins: [
        'stylelint-order',
        'stylelint-declaration-block-no-ignored-properties',
        'stylelint-plugin-defensive-css',
        'stylelint-high-performance-animation',
        'stylelint-gamut',
        '@double-great/stylelint-a11y',
        '@mrhenry/stylelint-mrhenry-attribute-selector-no-unknown',
        '@csstools/stylelint-no-invalid-at-import-rules-when-bundling',
    ],
    ignoreDisables: true,
    ignoreFiles: IGNORE_FILES,
    languageOptions: {
        ...taraz.languageOptions,
        directionality: { block: 'top-to-bottom', inline: 'left-to-right' },
    },
    overrides,
    rules: {
        '@csstools/stylelint-no-invalid-at-import-rules-when-bundling': true,
        '@mrhenry/stylelint-mrhenry-attribute-selector-no-unknown': true,
        'a11y/no-obsolete-attribute': true,
        'a11y/no-obsolete-element': true,
        'a11y/no-outline-none': true,
        'a11y/no-text-align-justify': true,
        'alpha-value-notation': 'number',
        'at-rule-property-required-list': { 'font-face': ['font-family', 'src'] },
        'color-hex-length': null,
        'comment-pattern': /^--- \[[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*\](?: -+(?<=^.{84}))?$/u,
        'custom-property-pattern': /^[a-z][a-z0-9]*(?:-(?:-\d+|[a-z0-9]+))*$/u,
        'declaration-property-value-disallowed-list': { '/^transition(?:-property)?$/i': [/(?<![\w-])all(?![\w-])/iu] },
        'defensive-css/no-accidental-hover': true,
        'defensive-css/no-unsafe-clamp-font-size': true,
        'defensive-css/no-unsafe-will-change': true,
        'defensive-css/require-dynamic-viewport-height': [true, { severity: 'error' }],
        'defensive-css/require-focus-visible': true,
        'defensive-css/require-forced-colors-focus': true,
        'defensive-css/require-overscroll-behavior': true,
        'display-notation': 'short',
        'font-weight-notation': ['numeric', { ignore: ['relative'] }],
        'function-disallowed-list': [VENDOR_PREFIX, new RegExp(`^(?:${colorFunctions}|device-cmyk)$`, 'iu')],
        'function-no-unknown': true,
        'function-url-no-scheme-relative': true,
        'function-url-scheme-allowed-list': ['data'],
        'gamut/color-no-out-gamut-range': true,
        'import-notation': 'string',
        'keyframe-selector-notation': 'percentage',
        'media-feature-name-disallowed-list': [/^(?:min-|max-)?device-(?:width|height|aspect-ratio)$/iu, VENDOR_PREFIX],
        'media-feature-name-no-vendor-prefix': null,
        'no-descending-specificity': null,
        'no-unknown-animations': true,
        'number-max-precision': null,
        'order/properties-order': [recess, { unspecified: 'bottomAlphabetical' }],
        'plugin/declaration-block-no-ignored-properties': true,
        'plugin/no-low-performance-animation-properties': [true, { ignore: 'paint-properties', ignoreProperties: ['display'] }],
        'projectwallace/no-anonymous-layers': true,
        'projectwallace/no-atrule-browserhacks': true,
        'projectwallace/no-duplicate-anchor-names': null,
        'projectwallace/no-duplicate-container-names': null,
        'projectwallace/no-duplicate-custom-properties': null,
        'projectwallace/no-duplicate-data-urls': true,
        'projectwallace/no-duplicate-keyframes': null,
        'projectwallace/no-duplicate-registered-properties': null,
        'projectwallace/no-invalid-property-registration': null,
        'projectwallace/no-invalid-z-index': null,
        'projectwallace/no-property-browserhacks': true,
        'projectwallace/no-pseudo-elements-in-is-where': null,
        'projectwallace/no-value-browserhacks': true,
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
