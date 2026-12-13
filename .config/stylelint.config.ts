import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, matchesGlob } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import patches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import type { Theme } from '@rasm/web-ui/theme';
import { type DSNode, fork } from 'css-tree';
import { Array, Match, Option, Record, Result, Schema } from 'effect';
import type { Config } from 'stylelint';
import recess from 'stylelint-config-recess-order/groups';
import taraz from 'stylelint-taraz';
import { themeReference } from 'stylelint-taraz/theme-loader';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VENDOR_PREFIX = '/^-(?!-)/';
const TOP = dirname(import.meta.dirname);
const THEME_CONFIG = 'theme.config.ts';
const DEFAULT_THEME_FILE = fileURLToPath(import.meta.resolve('@rasm/web-ui/theme'));
const IGNORE_FILES = [join(TOP, 'docs/research/**'), join(TOP, '**/dist/**'), join(TOP, 'tests/benchmarks/typescript/stylelint/fixtures/**')];

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        devDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        peerDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
    }),
);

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

const grammar = (type: string): { readonly keywords: readonly string[]; readonly functions: readonly string[] } => {
    const nodes = leaves({ type: 'Type', name: type, opts: null });
    return { keywords: nodes.flatMap((node) => (node.type === 'Keyword' ? [node.name] : [])), functions: nodes.flatMap((node) => (node.type === 'Type' ? [node.name.slice(0, -2)] : [])) };
};

const systemColors = grammar('system-color').keywords.join('|');
const easings = grammar('easing-function').keywords.join('|');
const colorFunctions = grammar('color-function')
    .functions.filter((name) => name !== 'oklch')
    .join('|');

// --- [SHEETS] --------------------------------------------------------------------------

const decodeManifest = Schema.decodeOption(Manifest);
const manifestOf = (file: string): Option.Option<string> => Option.fromNullishOr(findPackageJSON(pathToFileURL(file)));
const readManifest = (path: string) => decodeManifest(readFileSync(path, 'utf-8'));
const uiPackage = manifestOf(DEFAULT_THEME_FILE).pipe(
    Option.flatMap(readManifest),
    Option.flatMap(({ name }) => Option.fromNullishOr(name)),
);

const themeAt = <M>(file: string, pick: (module: M) => Theme) => themeReference(file, (target) => import(pathToFileURL(target).href).then((module: M) => Result.getOrThrow(pick(module).toCss())));
const defaultTheme = themeAt(DEFAULT_THEME_FILE, (module: { readonly Theme: typeof Theme }) => module.Theme.default);

const sheets = execFileSync('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard', '--deduplicate', '--', '*.css'], { cwd: TOP, encoding: 'utf-8' })
    .split('\0')
    .filter((file) => file.length > 0)
    .map((file) => join(TOP, file))
    .filter((file) => !IGNORE_FILES.some((glob) => matchesGlob(file, glob)) && existsSync(file));

const overrides = Record.collect(
    Array.groupBy(sheets, (file) => Option.getOrElse(manifestOf(file), () => file)),
    (owner, files) => {
        const themes = Option.liftPredicate(owner, (path) => path !== files[0]).pipe(
            Option.flatMap((path) =>
                Option.liftPredicate(join(dirname(path), THEME_CONFIG), existsSync).pipe(
                    Option.map((config) => themeAt(config, (module: { readonly default: Theme }) => module.default)),
                    Option.orElse(() =>
                        readManifest(path).pipe(
                            Option.filter((parsed) => Option.exists(uiPackage, (ui) => parsed.name === ui || [parsed.dependencies, parsed.devDependencies, parsed.peerDependencies].some((deps) => deps !== undefined && Object.hasOwn(deps, ui)))),
                            Option.map(() => defaultTheme),
                        ),
                    ),
                ),
            ),
            Option.toArray,
        );
        return { files, referenceFiles: [{ files }, ...themes] };
    },
);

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
        'comment-pattern': String.raw`^--- \[[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*\](?: -+(?<=^.{84}))?$`,
        'custom-property-pattern': String.raw`^[a-z][a-z0-9]*(?:-(?:-?\d+|[a-z0-9]+))*$`,
        'declaration-property-value-disallowed-list': { '/^transition(?:-property)?$/i': [/(?<![\w-])all(?![\w-])/iu] },
        'defensive-css/no-accidental-hover': true,
        'defensive-css/no-list-style-none': true,
        'defensive-css/no-unsafe-clamp-font-size': true,
        'defensive-css/no-unsafe-will-change': true,
        'defensive-css/require-dynamic-viewport-height': [true, { severity: 'error' }],
        'defensive-css/require-focus-visible': true,
        'defensive-css/require-forced-colors-focus': true,
        'defensive-css/require-overscroll-behavior': true,
        'display-notation': 'short',
        'font-weight-notation': ['numeric', { ignore: ['relative'] }],
        'function-disallowed-list': [VENDOR_PREFIX, `/^(?:${colorFunctions}|device-cmyk)$/i`],
        'function-url-no-scheme-relative': true,
        'function-url-scheme-allowed-list': ['data'],
        'gamut/color-no-out-gamut-range': true,
        'import-notation': 'string',
        'keyframe-selector-notation': 'percentage',
        'media-feature-name-disallowed-list': ['/^(min-|max-)?device-(width|height|aspect-ratio)$/i', VENDOR_PREFIX],
        'media-feature-name-no-vendor-prefix': null,
        'no-descending-specificity': null, // Compares selectors without establishing a conflicting declaration.
        'no-unknown-animations': true,
        'order/properties-order': [recess, { unspecified: 'bottomAlphabetical' }],
        'plugin/declaration-block-no-ignored-properties': true,
        'plugin/no-low-performance-animation-properties': [true, { ignore: 'paint-properties', ignoreProperties: ['display', 'overlay'] }],
        'projectwallace/no-anonymous-layers': true,
        'projectwallace/no-atrule-browserhacks': true,
        'projectwallace/no-duplicate-anchor-names': null, // Anchor scopes can reuse a name.
        'projectwallace/no-duplicate-container-names': null, // Queries resolve names against their own ancestors.
        'projectwallace/no-duplicate-custom-properties': null, // The core duplicate check owns declarations in the same block.
        'projectwallace/no-duplicate-data-urls': true,
        'projectwallace/no-duplicate-keyframes': null, // Conditional keyframes and layer overrides can reuse a name.
        'projectwallace/no-duplicate-registered-properties': null, // Conditional registrations can reuse a name.
        'projectwallace/no-invalid-property-registration': null, // Core grammar and taraz/require-typed-property own registrations.
        'projectwallace/no-property-browserhacks': true,
        'projectwallace/no-value-browserhacks': true,
        'property-disallowed-list': [VENDOR_PREFIX],
        'property-layout-mappings': 'flow-relative',
        'property-no-vendor-prefix': null,
        'relative-selector-nesting-notation': 'implicit',
        'selector-class-pattern': null,
        'selector-no-vendor-prefix': null,
        'selector-pseudo-class-disallowed-list': [VENDOR_PREFIX],
        'selector-pseudo-element-disallowed-list': [VENDOR_PREFIX],
        'time-min-milliseconds': [50, { ignore: ['delay'] }],
        'unit-layout-mappings': 'flow-relative',
        'value-keyword-case': ['lower', { ignoreKeywords: [`/^(?:${systemColors});?$/i`] }],
        'value-keyword-layout-mappings': 'flow-relative',
        'value-type-custom-property-required-list': [['color', 'easing-function'], { ignoreValues: ['transparent', 'currentcolor', `/^(?:${systemColors}|${easings})$/i`] }],
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default stylelintConfig;
