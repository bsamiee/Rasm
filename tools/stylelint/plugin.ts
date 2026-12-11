import { type ComponentValue, isFunctionNode, isSimpleBlockNode, isTokenNode, parseCommaSeparatedListOfComponentValues, parseListOfComponentValues, sourceIndices } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenHash, isTokenIdent, tokenize } from '@csstools/css-tokenizer';
import { Array, Function, Match, Option, type Record } from 'effect';
import { AtRule, type Container, Declaration, type Node, parse, Processor, Result, type Root } from 'postcss';
import stylelint, { type Config, type PostcssResult, type Rule } from 'stylelint';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = {
    readonly raw: string;
    readonly start: number;
    readonly end: number;
};

type TokenLoader = (file: string) => Promise<readonly string[]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRID_MINMAX = 'rasm/grid-minmax';
const UNIT_DISALLOWED = 'rasm/document-declaration-property-unit-disallowed-list';
const NESTING_REQUIRED = 'rasm/document-rule-nesting-at-rule-required-list';
const UNKNOWN_CUSTOM_MEDIA = 'rasm/document-no-unknown-custom-media';
const UNKNOWN_CUSTOM_PROPERTIES = 'rasm/document-no-unknown-custom-properties';
const NO_RAW_LITERALS = 'rasm/no-raw-literals-in-custom-properties';
const REQUIRE_LAYER = 'rasm/require-layer';

const FORBIDDEN_FUNCTIONS = new Set(['oklch', 'oklab', 'lab', 'lch', 'rgb', 'rgba', 'hsl', 'hsla', 'hwb', 'color', 'device-cmyk', 'ictcp', 'jzazbz', 'jzczhz', 'hdr-color', 'cubic-bezier', 'linear', 'steps']);

const DEFAULT_ISOLATED_UNITS = { '/.*/': ['rem'] } as const;

const REGEX_STRING = /^\/(?<pattern>.+)\/(?<flags>[a-z]*)$/u;

const UNKNOWN_CUSTOM_PROPERTY_TEXT = /Unknown custom property "(?<prop>--[^"]+)"/u;

const parsedSheets = new Map<string, Root>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEnabled = (primary: unknown): boolean => primary !== false && primary !== null && primary !== undefined;

const ancestors = (node: Node): readonly Node[] => Array.unfold(node.parent, (current) => Option.map(Option.fromNullishOr(current), (held) => [held, held.parent] as const));

const isLayerAtRule = (node: Node): node is AtRule => node instanceof AtRule && /^layer$/iu.test(node.name);

const inTokensLayer = (node: Node): boolean => ancestors(node).some((ancestor) => isLayerAtRule(ancestor) && /^tokens(?:\.|$)/iu.test(ancestor.params.trim()));

const hasHostSelector = (container: Container): boolean => (container.nodes ?? []).some((node) => (node.type === 'rule' && node.selectors.some((selector) => /^:host\b/iu.test(selector))) || (node instanceof AtRule && hasHostSelector(node)));

const declarationValueOffset = (declaration: Declaration): number => declaration.prop.length + (declaration.raws.between?.length ?? 2);

const resolveTokenRoots = (tokenSheets: TokenLoader | undefined, root: Root): Promise<readonly Root[]> =>
    Option.all({
        load: Option.fromUndefinedOr(tokenSheets),
        file: Option.fromNullishOr(root.source?.input.file),
    }).pipe(
        Option.match({
            onNone: () => Promise.resolve(Array.empty<Root>()),
            onSome: ({ load, file }) => load(file).then((sheets) => sheets.map((css) => parsedSheets.getOrInsertComputed(css, (text) => parse(text)))),
        }),
    );

const freshResult = (root: Root, result: PostcssResult, extraRoots: readonly Root[] = []): PostcssResult =>
    Object.assign(new Result(new Processor(), root, {}), {
        stylelint: { ...result.stylelint, referenceRoots: [...result.stylelint.referenceRoots, ...extraRoots] },
    });

const forwardWarning = (ruleName: string, delegated: string, result: PostcssResult) => (warning: { readonly text: string; readonly node: Node; readonly line: number; readonly column: number; readonly endLine?: number | undefined; readonly endColumn?: number | undefined }) => {
    stylelint.utils.report({
        ruleName,
        result,
        message: warning.text.replace(` (${delegated})`, ''),
        node: warning.node,
        start: { line: warning.line, column: warning.column },
        end: { line: warning.endLine ?? warning.line, column: warning.endColumn ?? warning.column },
    });
};

const findLooseTracks = (nodes: readonly ComponentValue[]): readonly Span[] =>
    nodes.flatMap(
        Match.type<ComponentValue>().pipe(
            Match.when(isFunctionNode, (node) => (/^(?:minmax|fit-content)$/iu.test(node.getName()) ? [] : findLooseTracks(node.value))),
            Match.when(isSimpleBlockNode, (node) => findLooseTracks(node.value)),
            Match.when(isTokenNode, (node) => (isTokenDimension(node.value) && /^fr$/iu.test(node.value[4].unit) ? [{ raw: node.value[1], start: node.value[2], end: node.value[3] + 1 }] : [])),
            Match.orElse(Array.empty<Span>),
        ),
    );

const looseTracks = (value: string): readonly Span[] => findLooseTracks(parseListOfComponentValues(tokenize({ css: value })));

const findRawLiterals = (nodes: readonly ComponentValue[]): readonly Span[] =>
    nodes.flatMap(
        Match.type<ComponentValue>().pipe(
            Match.when(isFunctionNode, (node) =>
                Match.value(node.getName().toLowerCase()).pipe(
                    Match.when(
                        (name) => FORBIDDEN_FUNCTIONS.has(name),
                        () => {
                            const [start, end] = sourceIndices(node);
                            return [{ raw: node.toString(), start, end: end + 1 }];
                        },
                    ),
                    Match.when('url', Array.empty<Span>),
                    Match.orElse(() => findRawLiterals(node.value)),
                ),
            ),
            Match.when(isSimpleBlockNode, (node) => findRawLiterals(node.value)),
            Match.when(isTokenNode, (node) => (isTokenHash(node.value) ? [{ raw: node.value[1], start: node.value[2], end: node.value[3] + 1 }] : [])),
            Match.orElse(Array.empty<Span>),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Stylelint = {
    plugins: [
        stylelint.createPlugin(
            GRID_MINMAX,
            Object.assign(
                (primary: unknown): ReturnType<Rule> =>
                    (root, result) => {
                        if (isEnabled(primary)) {
                            root.walkDecls(/^grid-(?:template|auto)-(?:columns|rows)$/iu, (declaration) => {
                                const offset = declarationValueOffset(declaration);
                                looseTracks(declaration.value).forEach((track) => {
                                    stylelint.utils.report({
                                        ruleName: GRID_MINMAX,
                                        result,
                                        node: declaration,
                                        index: offset + track.start,
                                        endIndex: offset + track.end,
                                        message: `Unexpected track size of "${track.raw}" outside minmax(). To prevent grid content blowouts, use "minmax(0, ${track.raw})" instead.`,
                                        fix: () => {
                                            declaration.assign({
                                                value: looseTracks(declaration.value)
                                                    .toReversed()
                                                    .reduce((value, loose) => `${value.slice(0, loose.start)}minmax(0, ${loose.raw})${value.slice(loose.end)}`, declaration.value),
                                            });
                                        },
                                    });
                                });
                            });
                        }
                    },
                { ruleName: GRID_MINMAX, messages: {}, meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/minmax', fixable: true } },
            ),
        ),
        stylelint.createPlugin(
            UNIT_DISALLOWED,
            Object.assign(
                (primary: unknown, secondary?: { readonly isolated?: Record.ReadonlyRecord<string, readonly string[]> }): ReturnType<Rule> =>
                    (root, result) =>
                        isEnabled(primary)
                            ? stylelint.utils.checkAgainstRule(
                                  {
                                      ruleName: 'declaration-property-unit-disallowed-list',
                                      ruleSettings: hasHostSelector(root) ? (secondary?.isolated ?? DEFAULT_ISOLATED_UNITS) : primary,
                                      root,
                                      result: freshResult(root, result),
                                  },
                                  forwardWarning(UNIT_DISALLOWED, 'declaration-property-unit-disallowed-list', result),
                              )
                            : undefined,
                { ruleName: UNIT_DISALLOWED, messages: {} },
            ),
        ),
        stylelint.createPlugin(
            NESTING_REQUIRED,
            Object.assign(
                (primary: unknown): ReturnType<Rule> =>
                    (root, result) =>
                        isEnabled(primary) && [root, ...result.stylelint.referenceRoots].some((sheet) => sheet.some(isLayerAtRule))
                            ? stylelint.utils.checkAgainstRule({ ruleName: 'rule-nesting-at-rule-required-list', ruleSettings: primary, root, result: freshResult(root, result) }, forwardWarning(NESTING_REQUIRED, 'rule-nesting-at-rule-required-list', result))
                            : undefined,
                { ruleName: NESTING_REQUIRED, messages: {} },
            ),
        ),
        stylelint.createPlugin(
            UNKNOWN_CUSTOM_MEDIA,
            Object.assign(
                (primary: unknown, secondary?: { readonly tokenSheets?: TokenLoader }): ReturnType<Rule> =>
                    (root, result) =>
                        isEnabled(primary)
                            ? resolveTokenRoots(secondary?.tokenSheets, root).then((roots) => stylelint.utils.checkAgainstRule({ ruleName: 'no-unknown-custom-media', ruleSettings: primary, root, result: freshResult(root, result, roots) }, forwardWarning(UNKNOWN_CUSTOM_MEDIA, 'no-unknown-custom-media', result)))
                            : undefined,
                { ruleName: UNKNOWN_CUSTOM_MEDIA, messages: {} },
            ),
        ),
        stylelint.createPlugin(
            UNKNOWN_CUSTOM_PROPERTIES,
            Object.assign(
                (primary: unknown, secondary?: { readonly tokenSheets?: TokenLoader; readonly runtimeProperties?: readonly (string | RegExp)[] }): ReturnType<Rule> =>
                    (root, result) =>
                        isEnabled(primary)
                            ? resolveTokenRoots(secondary?.tokenSheets, root).then((roots) =>
                                  stylelint.utils.checkAgainstRule({ ruleName: 'no-unknown-custom-properties', ruleSettings: primary, root, result: freshResult(root, result, roots) }, (warning) => {
                                      const prop = UNKNOWN_CUSTOM_PROPERTY_TEXT.exec(warning.text)?.groups?.['prop'];
                                      const runtimeProperties = secondary?.runtimeProperties ?? [];
                                      const ignored =
                                          prop !== undefined &&
                                          (runtimeProperties.some((pattern) =>
                                              pattern instanceof RegExp
                                                  ? pattern.test(prop)
                                                  : Option.fromNullishOr(REGEX_STRING.exec(pattern)?.groups).pipe(
                                                        Option.flatMap(({ pattern: body, flags }) => Option.map(Option.fromUndefinedOr(body), (source) => new RegExp(source, flags ?? '').test(prop))),
                                                        Option.getOrElse(() => pattern === prop),
                                                    ),
                                          ) ||
                                              ancestors(warning.node).some(
                                                  (ancestor) =>
                                                      ancestor instanceof AtRule &&
                                                      /^function$/iu.test(ancestor.name) &&
                                                      parseListOfComponentValues(tokenize({ css: ancestor.params }))
                                                          .filter(isFunctionNode)
                                                          .slice(0, 1)
                                                          .flatMap((fn) => parseCommaSeparatedListOfComponentValues(fn.value.flatMap((item) => item.tokens())))
                                                          .some((group) =>
                                                              Option.exists(
                                                                  Array.findFirst(group, (item) => isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value.startsWith('--')),
                                                                  (item) => isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value === prop,
                                                              ),
                                                          ),
                                              ));
                                      Option.liftPredicate(warning, () => !ignored).pipe(Option.match({ onNone: Function.constVoid, onSome: forwardWarning(UNKNOWN_CUSTOM_PROPERTIES, 'no-unknown-custom-properties', result) }));
                                  }),
                              )
                            : undefined,
                { ruleName: UNKNOWN_CUSTOM_PROPERTIES, messages: {} },
            ),
        ),
        stylelint.createPlugin(
            NO_RAW_LITERALS,
            Object.assign(
                (primary: unknown): ReturnType<Rule> =>
                    (root, result) => {
                        if (!isEnabled(primary)) {
                            return;
                        }
                        root.walkDecls(/^--/u, (declaration) => {
                            Option.liftPredicate(declaration, (decl) => !inTokensLayer(decl)).pipe(
                                Option.match({
                                    onNone: Function.constVoid,
                                    onSome: (decl) => {
                                        const offset = declarationValueOffset(decl);
                                        findRawLiterals(parseListOfComponentValues(tokenize({ css: decl.value }))).forEach((literal) => {
                                            stylelint.utils.report({
                                                ruleName: NO_RAW_LITERALS,
                                                result,
                                                node: decl,
                                                index: offset + literal.start,
                                                endIndex: offset + literal.end,
                                                message: `Unexpected raw literal "${literal.raw}" in custom property "${decl.prop}" outside @layer tokens.`,
                                            });
                                        });
                                    },
                                }),
                            );
                        });
                        return stylelint.utils.checkAgainstRule({ ruleName: 'color-named', ruleSettings: 'never', root, result: freshResult(root, result) }, (warning) => {
                            Option.liftPredicate(warning, ({ node }) => node instanceof Declaration && node.prop.startsWith('--') && !inTokensLayer(node)).pipe(Option.match({ onNone: Function.constVoid, onSome: forwardWarning(NO_RAW_LITERALS, 'color-named', result) }));
                        });
                    },
                { ruleName: NO_RAW_LITERALS, messages: {} },
            ),
        ),
        stylelint.createPlugin(
            REQUIRE_LAYER,
            Object.assign(
                (primary: unknown): ReturnType<Rule> =>
                    (root, result) => {
                        if (isEnabled(primary)) {
                            root.walkRules((rule) => {
                                const unlayered = rule.parent?.type !== 'rule' && !ancestors(rule).some((ancestor) => isLayerAtRule(ancestor) && ancestor.params.trim().length > 0);
                                Option.liftPredicate(rule, () => unlayered).pipe(
                                    Option.match({
                                        onNone: Function.constVoid,
                                        onSome: (node) =>
                                            stylelint.utils.report({
                                                ruleName: REQUIRE_LAYER,
                                                result,
                                                node,
                                                message: `Expected rule "${node.selector}" to be nested inside a named @layer.`,
                                            }),
                                    }),
                                );
                            });
                        }
                    },
                { ruleName: REQUIRE_LAYER, messages: {} },
            ),
        ),
    ],
    syntax: {
        atRules: {
            function: {
                prelude: "<function-token> <function-parameter>#? ','? ) [ returns <css-type> ]?",
                descriptors: { result: '<declaration-value>?' },
            },
        },
        properties: {
            'animation-trigger': 'none | [ <dashed-ident> <custom-ident>+ ]#',
            'timeline-trigger': "none | [ <'timeline-trigger-name'> <'timeline-trigger-source'> [ <'timeline-trigger-range'> ]? ]#",
            'trigger-scope': 'none | all | <dashed-ident>#',
            'corner-shape': "<'corner-top-left-shape'>{1,4}",
            'text-fit': '[ none | grow | shrink ] [ consistent | per-line | per-line-all ]? <percentage>?',
        },
        types: {
            integer: '| <sibling-index()> | <sibling-count()>',
            'sibling-index()': 'sibling-index( )',
            'sibling-count()': 'sibling-count( )',
            'if()': 'if( [ <if-branch> ; ]* <if-branch> ;? )',
            'scroll-state()': 'scroll-state( <scroll-state-query> )',
        },
    } satisfies NonNullable<NonNullable<Config['languageOptions']>['syntax']>,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stylelint };
