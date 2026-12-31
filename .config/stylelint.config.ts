import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, matchesGlob } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import patches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import wallace from '@projectwallace/stylelint-plugin';
import webMotion from '@rasm/web-motion/package.json' with { type: 'json' };
import webUi from '@rasm/web-ui/package.json' with { type: 'json' };
import type { Theme } from '@rasm/web-ui/theme';
import { type DSNode, fork } from 'css-tree';
import { Array, Match, Predicate, Result, Schema, String, Struct } from 'effect';
import stylelint, { type Config } from 'stylelint';
import recess from 'stylelint-config-recess-order/groups';
import taraz from 'stylelint-taraz';
import { themeReference } from 'stylelint-taraz/theme-reference';

// --- [VALUES] --------------------------------------------------------------------------

const VENDOR_PREFIX = /^-(?!-)/v;
const WORKSPACE_ROOT = dirname(import.meta.dirname);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CSS_GRAMMAR]

const { findAll, lexer, parse } = fork(patches.next);

const grammar = (name: string): readonly DSNode[] => Array.fromNullishOr(lexer.getType(name)?.syntax).flatMap(leaves);
const leaves: (node: DSNode) => readonly DSNode[] = Match.type<DSNode>().pipe(
    Match.discriminators('type')({ Group: ({ terms }) => terms.flatMap(leaves), Multiplier: ({ term }) => leaves(term), Type: (node) => (node.name.endsWith('()') ? [node] : grammar(node.name)) }),
    Match.orElse((node) => [node]),
);
const keywords = (name: string) =>
    grammar(name)
        .flatMap((node) => (node.type === 'Keyword' ? [RegExp.escape(node.name)] : []))
        .join('|');
const colorFunctions = grammar('color-function')
    .flatMap((node) => (node.type === 'Type' && node.name !== 'oklch()' && node.name !== 'alpha()' ? [RegExp.escape(node.name.slice(0, -2))] : []))
    .join('|');
const easings = keywords('easing-function');
const systemColors = keywords('system-color');
const axisShorthands = [...stylelint.reference.longhandSubPropertiesOfShorthandProperties].flatMap(([name, longhands]) => {
    const parts = [...longhands];
    return parts.some((part) => part.includes('top') || part.endsWith('-x')) && parts.some((part) => part.includes('bottom') || part.endsWith('-y')) ? [name] : [];
});
const tokenUnits = {
    ...Struct.Record(['ms', 's'], [/^--/v, /^(?:animation|transition)(?:-(?:delay|duration))?$/v]),
    '%': 'color-mix()',
    px: [/^--(?:\w+-)*(?:blur|gap|gutter|height|margin|padding|radius|shadow|size|space|travel|width)(?:-|$)/v, /^border(?:-\w+)*-radius$/v, /^(?:column-|row-)?gap$/v, /^(?:margin|padding)(?:-|$)/v, /^(?:max-|min-)?(?:block|inline)-size$/v, /^(?:box|text)-shadow$/v, /^translate(?:(?:3d|[xyz])?\(\))?$/v],
};

// --- [STYLESHEET_REFERENCES]

const decodeManifest = Schema.decodeSync(
    Schema.fromJsonString(
        Schema.Struct({ ...Struct.Record(['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'], Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey)), exports: Schema.String.pipe(Schema.NullOr, Schema.Tree, Schema.optionalKey), name: Schema.optionalKey(Schema.String) }),
    ),
);

const themeCss = (theme: Theme) => Result.getOrThrow(theme.toCss());
const defaultThemes = {
    [webUi.name]: themeReference(fileURLToPath(import.meta.resolve('@rasm/web-ui/theme')), () => import('@rasm/web-ui/theme').then((module) => themeCss(module.Theme.of({})))),
    [webMotion.name]: themeReference(fileURLToPath(import.meta.resolve('@rasm/web-motion/scheme')), () => import('@rasm/web-motion/scheme').then((module) => module.MotionScheme.default.toCss())),
};
const sheets = execFileSync('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard', '--deduplicate', '--', ':(glob)**/*.css'], { cwd: WORKSPACE_ROOT, encoding: 'utf-8' })
    .split('\0')
    .filter(String.isNonEmpty)
    .map((file) => join(WORKSPACE_ROOT, file))
    .filter(existsSync);

const exportTargets = (value: Schema.Tree<string | null>): readonly string[] => (Predicate.isString(value) ? [value] : Object.values(value ?? {}).flatMap(exportTargets));

const packages = [...Map.groupBy(sheets, (file) => findPackageJSON(pathToFileURL(file)))].map(([manifest = join(WORKSPACE_ROOT, 'package.json'), files]) => {
    const { name, exports, ...declared } = decodeManifest(readFileSync(manifest, 'utf-8'));
    const patterns = exportTargets(exports ?? null).map((target) => join(dirname(manifest), target));
    const dependencies = new Set([...Array.fromNullishOr(name), ...Object.values(declared).flatMap(Struct.keys)]);
    return { config: join(dirname(manifest), 'theme.config.ts'), dependencies, files, name, patterns, usesTheme: Object.hasOwn(declared.dependencies ?? {}, webUi.name) };
});

const registrations = (file: string) => {
    const sheet = parse(readFileSync(file, 'utf-8'), { parseRulePrelude: false, parseValue: false });
    return findAll(sheet, (node) => node.type === 'Atrule' && /^property$/iv.test(node.name))
        .flatMap((node) => (node.type === 'Atrule' ? Array.fromNullishOr(node.prelude) : []))
        .flatMap((prelude) => (prelude.type === 'Raw' ? Array.fromNullishOr(/^--[\w\-]+/v.exec(prelude.value)?.[0]) : prelude.children.toArray().flatMap((node) => (node.type === 'Identifier' ? [node.name] : []))));
};

const overrides = packages.flatMap(({ config, dependencies, files, name, patterns, usesTheme }) => {
    const imported = packages.flatMap((peer) => (peer.name !== undefined && peer.name !== name && dependencies.has(peer.name) ? peer.files : []));
    const configured = existsSync(config);
    const theme = configured ? themeReference(config, (target) => import(pathToFileURL(target).href).then((module: { readonly default: Theme }) => themeCss(module.default))) : Object.entries(defaultThemes).find(([owner]) => dependencies.has(owner))?.[1];
    const references = [...imported, ...Array.fromNullishOr(theme)];
    return files.map((file) => ({
        files: file,
        referenceFiles: [...files.filter((sibling) => sibling !== file), ...references],
        rules: { ...((configured || usesTheme) && { 'taraz/no-raw-token-literals': [true, { tokenLayers: [], tokenUnits }] }), ...(patterns.some((pattern) => matchesGlob(file, pattern)) && { 'projectwallace/no-unused-custom-properties': [true, { ignore: registrations(file) }] }) },
    }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const stylelintConfig: Config = {
    ignoreDisables: true,
    languageOptions: { ...taraz.languageOptions, directionality: { block: 'top-to-bottom', inline: 'left-to-right' } },

    extends: ['stylelint-config-standard', '@double-great/stylelint-a11y/strict', 'stylelint-plugin-defensive-css/configs/strict', taraz],
    plugins: [...wallace, '@csstools/stylelint-no-invalid-at-import-rules-when-bundling', '@mrhenry/stylelint-mrhenry-attribute-selector-no-unknown', 'stylelint-order'],

    rules: {
        // --- [PLUGIN_RULES]

        ...Object.fromEntries(wallace.flatMap((plugin) => ('ruleName' in plugin && !/\/m(?:ax|in)-/v.test(plugin.ruleName) ? [[plugin.ruleName, true]] : []))),
        '@csstools/stylelint-no-invalid-at-import-rules-when-bundling': true,
        '@mrhenry/stylelint-mrhenry-attribute-selector-no-unknown': true,
        'defensive-css/no-unsafe-clamp-font-size': [true, { reportUnresolvable: false }],
        'order/properties-order': [recess, { unspecified: 'bottomAlphabetical' }],

        // --- [CORE_RULES]

        'alpha-value-notation': 'number',
        'at-rule-property-required-list': { 'font-face': ['font-family', 'src'] },
        'custom-property-pattern': /^[a-z][0-9a-z]*(?:-(?:-\d+|[0-9a-z]+))*$/v,
        'display-notation': 'short',
        'font-weight-notation': ['numeric', { ignore: ['relative'] }],
        'function-disallowed-list': [VENDOR_PREFIX, new RegExp(`^(?:${colorFunctions}|device-cmyk)$`, 'iu')],
        'function-no-unknown': true,
        'function-url-no-scheme-relative': true,
        'function-url-scheme-allowed-list': ['data'],
        'import-notation': 'string',
        'keyframe-selector-notation': 'percentage',
        'media-feature-name-disallowed-list': [/^(?:max-|min-)?device-(?:aspect-ratio|height|width)$/iv, VENDOR_PREFIX],
        'no-unknown-animations': true,
        'property-disallowed-list': [VENDOR_PREFIX],
        'property-layout-mappings': ['flow-relative', { ignoreProperties: axisShorthands }],
        'relative-selector-nesting-notation': 'implicit',
        'selector-pseudo-class-disallowed-list': [VENDOR_PREFIX],
        'selector-pseudo-element-disallowed-list': [VENDOR_PREFIX],
        'unit-layout-mappings': 'flow-relative',
        'unit-no-unknown': true,
        'value-keyword-case': ['lower', { ignoreKeywords: [new RegExp(`^(?:${systemColors});?$`, 'iu')] }],
        'value-keyword-layout-mappings': 'flow-relative',
        'value-type-custom-property-required-list': [['color', 'easing-function'], { ignoreValues: ['transparent', 'currentcolor', new RegExp(`^(?:${systemColors}|${easings})$`, 'iu')] }],

        // --- [HOLDS_CODE_TO_A_NUMBER]

        'a11y/font-size-is-readable': null,
        'a11y/line-height-is-vertical-rhythmed': null,
        'a11y/no-spread-text': null,
        'defensive-css/no-unsafe-will-change': null,
        'number-max-precision': null,

        // --- [ANOTHER_ROW_OWNS_IT]

        'color-function-alias-notation': null,
        'color-function-notation': null,
        'color-hex-length': null,
        'defensive-css/no-mixed-vendor-prefixes': null,
        'defensive-css/require-at-layer': null,
        'defensive-css/require-custom-property-fallback': null,
        'defensive-css/require-grid-minmax': null,
        'defensive-css/require-system-font-fallback': null,
        'media-feature-name-no-vendor-prefix': null,
        'projectwallace/no-duplicate-keyframes': null,
        'projectwallace/no-duplicate-registered-properties': null,
        'projectwallace/no-invalid-property-registration': null,
        'projectwallace/no-invalid-z-index': null,
        'projectwallace/no-pseudo-elements-in-is-where': null,
        'property-no-vendor-prefix': null,
        'selector-no-vendor-prefix': null,

        // --- [REFUSES_EXPRESSION_FORMS]

        'defensive-css/require-pure-selectors': null,
        'projectwallace/no-property-shorthand': null,

        // --- [DEMANDS_TEXT_NO_READER_USES]

        'defensive-css/require-background-repeat': null,
        'defensive-css/require-named-grid-lines': null,
        'defensive-css/require-overscroll-behavior': null,
        'projectwallace/no-missing-if-else': null,

        // --- [REPORTS_CORRECT_CODE]

        'a11y/content-property-no-static-value': null,
        'a11y/media-prefers-color-scheme': null,
        'a11y/media-prefers-reduced-motion': null,
        'a11y/no-display-none': null,
        'a11y/no-outline-none': null,
        'a11y/selector-pseudo-class-focus': null,
        'defensive-css/no-fixed-sizes': null,
        'defensive-css/no-user-select-none': null,
        'defensive-css/require-flex-wrap': null,
        'defensive-css/require-focus-visible': null,
        'defensive-css/require-forced-colors-focus': null,
        'defensive-css/require-prefers-reduced-motion': null,
        'defensive-css/require-scrollbar-gutter': null,
        'no-descending-specificity': null,
        'projectwallace/no-duplicate-anchor-names': null,
        'projectwallace/no-duplicate-container-names': null,
        'projectwallace/no-duplicate-custom-properties': null,
        'projectwallace/no-duplicate-font-faces': null,
        'selector-class-pattern': null,
        'selector-not-notation': null,
    },

    overrides,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default stylelintConfig;
