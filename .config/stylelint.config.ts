import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import patches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import recommended from '@rasm/stylelint/configs/recommended';
import { themeReference } from '@rasm/stylelint/theme-loader';
import { Array, Option, Result, Schema } from 'effect';
import type { Config } from 'stylelint';
import recess from 'stylelint-config-recess-order/groups';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VENDOR_PREFIX = '/^-(?!-)/';
const TOP = dirname(import.meta.dirname);
const UI_PACKAGE = '@rasm/web-ui';
const DEFAULT_THEME_FILE = fileURLToPath(import.meta.resolve('@rasm/web-ui/theme'));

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

const systemColors = (patches.next.types['system-color'] ?? '')
    .split('|')
    .map((term) => term.trim())
    .filter((term) => term.length > 0 && !term.startsWith('<'))
    .join('|');

const easings = [
    ...(patches.next.types['cubic-bezier-easing-function'] ?? '')
        .split('|')
        .map((term) => term.trim())
        .filter((term) => term.length > 0 && !term.startsWith('<')),
    'linear',
    'step-start',
    'step-end',
].join('|');

const colorFunctions = [...(patches.next.types['color-function'] ?? '').matchAll(/<(?<name>[^>]+)\(\)>/gu)]
    .flatMap(({ groups }) => Array.fromNullishOr(groups?.['name']))
    .filter((name) => name !== 'oklch')
    .join('|');

// --- [SHEETS] --------------------------------------------------------------------------

const sheets = execFileSync('git', ['ls-files', '-z', '--', '*.css'], { cwd: TOP, encoding: 'utf-8' })
    .split('\0')
    .filter((file) => file.length > 0)
    .map((file) => join(TOP, file))
    .filter(existsSync)
    .map((at) => {
        const manifest = Option.fromNullishOr(findPackageJSON(pathToFileURL(at)));
        return { at, manifest, owner: Option.getOrElse(manifest, () => at) };
    });

const sheetsByOwner = Array.groupBy(sheets, ({ owner }) => owner);
const themeRefCache = new Map<string, ReturnType<typeof themeReference>>();
const uiDepCache = new Map<string, boolean>();
const decodeManifest = Schema.decodeOption(Manifest);

const defaultThemeReference = themeReference(DEFAULT_THEME_FILE, () => import('@rasm/web-ui/theme').then(({ Theme }) => Result.getOrThrow(Theme.default.toCss())));

// --- [STYLELINT] -----------------------------------------------------------------------

const stylelintConfig: Config = {
    extends: ['stylelint-config-standard', '@projectwallace/stylelint-plugin/configs/correctness', recommended],
    plugins: ['stylelint-use-nesting', 'stylelint-order', 'stylelint-declaration-block-no-ignored-properties', 'stylelint-plugin-defensive-css', 'stylelint-high-performance-animation', 'stylelint-gamut', '@double-great/stylelint-a11y'],
    ignoreDisables: true,
    ignoreFiles: [join(TOP, '.artifacts/**'), join(TOP, '.cache/**'), join(TOP, 'assets/**'), join(TOP, '**/dist/**')],
    languageOptions: {
        directionality: { block: 'top-to-bottom', inline: 'left-to-right' },
    },
    overrides: [
        ...sheets.map(({ at, manifest, owner }) => ({
            files: [at],
            referenceFiles: [
                ...(sheetsByOwner[owner] ?? []).filter((other) => other.at !== at).map((other) => other.at),
                ...manifest.pipe(
                    Option.flatMap((manifestPath) => {
                        const config = join(dirname(manifestPath), 'theme.config.ts');
                        return Option.liftPredicate(config, existsSync).pipe(
                            Option.map((themePath) =>
                                themeRefCache.getOrInsertComputed(themePath, (path) => themeReference(path, (target) => import(pathToFileURL(target).href).then(({ default: theme }: { readonly default: { readonly toCss: () => Result.Result<string, unknown> } }) => Result.getOrThrow(theme.toCss())))),
                            ),
                            Option.orElse(() =>
                                Option.liftPredicate(manifestPath, (path) =>
                                    uiDepCache.getOrInsertComputed(path, (target) =>
                                        Option.exists(decodeManifest(readFileSync(target, 'utf-8')), (parsed) => parsed.name === UI_PACKAGE || UI_PACKAGE in (parsed.dependencies ?? {}) || UI_PACKAGE in (parsed.devDependencies ?? {}) || UI_PACKAGE in (parsed.peerDependencies ?? {})),
                                    ),
                                ).pipe(Option.map(() => defaultThemeReference)),
                            ),
                        );
                    }),
                    Option.toArray,
                ),
            ],
        })),
        {
            files: [join(TOP, 'products/apps/chrome/{mezrab,varaq}/**/*.css'), join(TOP, 'products/web/portfolio/**/*.css')],
            rules: {
                'a11y/no-text-align-justify': null,
                'no-descending-specificity': null,
                'rasm/blink-compositor-traps': null,
                'rasm/no-raw-token-literals': null,
                'rasm/no-unknown-custom-properties': null,
                'rasm/require-layer': null,
                'rasm/require-typed-property': null,
            },
        },
    ],
    rules: {
        'a11y/no-obsolete-attribute': true,
        'a11y/no-obsolete-element': true,
        'a11y/no-outline-none': true,
        'a11y/no-text-align-justify': true,
        'alpha-value-notation': 'number',
        'at-rule-property-required-list': { 'font-face': ['font-family', 'src'] },
        'color-named': 'never',
        'color-no-hex': true,
        'comment-pattern': String.raw`^--- \[[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*\](?: -+(?<=^.{84}))?$`,
        'csstools/use-nesting': 'always',
        'custom-property-pattern': String.raw`^[a-z][a-z0-9]*(?:-(?:-?\d+|[a-z0-9]+))*$`,
        'declaration-property-value-disallowed-list': { '/^transition/': [/(?<![\w-])all(?![\w-])/u], '/^(?!--)/': [/(?:^|[\s(,])-(?!-)[a-z]+-/iu] },
        'defensive-css/no-accidental-hover': true,
        'defensive-css/no-list-style-none': true,
        'defensive-css/no-unsafe-clamp-font-size': true,
        'defensive-css/no-unsafe-will-change': true,
        'defensive-css/require-dynamic-viewport-height': [true, { fix: true }],
        'defensive-css/require-focus-visible': true,
        'defensive-css/require-forced-colors-focus': true,
        'defensive-css/require-overscroll-behavior': true,
        'font-weight-notation': ['numeric', { ignore: ['relative'] }],
        'function-disallowed-list': [`/^(?:${colorFunctions}|device-cmyk)$/i`],
        'function-linear-gradient-no-nonstandard-direction': true,
        'function-no-unknown': true,
        'function-url-no-scheme-relative': true,
        'function-url-scheme-allowed-list': ['data'],
        'gamut/color-no-out-gamut-range': true,
        'import-notation': 'string',
        'keyframe-selector-notation': 'percentage',
        'max-nesting-depth': [3, { ignore: ['blockless-at-rules'], ignoreAtRules: ['starting-style'] }],
        'media-feature-name-disallowed-list': ['/^(min-|max-)?device-(width|height|aspect-ratio)$/i', VENDOR_PREFIX],
        'no-descending-specificity': true,
        'no-unknown-animations': true,
        'order/order': ['custom-properties', 'declarations', 'rules', 'at-rules'],
        'order/properties-order': [recess, { unspecified: 'bottomAlphabetical' }],
        'plugin/declaration-block-no-ignored-properties': true,
        'plugin/no-low-performance-animation-properties': [true, { ignore: 'paint-properties', ignoreProperties: ['display', 'overlay'] }],
        'projectwallace/no-anonymous-layers': true,
        'projectwallace/no-atrule-browserhacks': true,
        'projectwallace/no-duplicate-custom-properties': null,
        'projectwallace/no-duplicate-data-urls': true,
        'projectwallace/no-property-browserhacks': true,
        'projectwallace/no-value-browserhacks': true,
        'property-disallowed-list': [VENDOR_PREFIX],
        'property-layout-mappings': 'flow-relative',
        'rasm/blink-compositor-traps': true,
        'relative-selector-nesting-notation': 'implicit',
        'selector-class-pattern': '^(?:[a-z][a-z0-9]*(?:-[a-z0-9]+)*|textLayer)$',
        'selector-disallowed-list': [String.raw`/\.react-aria-/`],
        'selector-pseudo-class-disallowed-list': [VENDOR_PREFIX],
        'selector-pseudo-element-disallowed-list': [VENDOR_PREFIX],
        'time-min-milliseconds': [50, { ignore: ['delay'] }],
        'unit-layout-mappings': 'flow-relative',
        'unit-no-unknown': true,
        'value-keyword-case': ['lower', { ignoreKeywords: [`/^(?:${systemColors});?$/i`] }],
        'value-keyword-layout-mappings': 'flow-relative',
        'value-type-custom-property-required-list': [['color', 'easing-function'], { ignoreValues: ['transparent', 'currentcolor', `/^(?:${systemColors}|${easings})$/i`] }],
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default stylelintConfig;
