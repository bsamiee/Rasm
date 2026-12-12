import { color } from '@csstools/css-color-parser';
import { type ComponentValue, isTokenNode, parseCommaSeparatedListOfComponentValues } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenIdent, isTokenNumeric, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Option, Record, Schema } from 'effect';
import { type AtRule, type Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [TYPES] ---------------------------------------------------------------------------

type TypedFinding = { readonly node: AtRule | Declaration; readonly message: 'untyped' | 'dependentInitialValue'; readonly args: readonly [string, string]; readonly span: { readonly start: number; readonly end: number } };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEPENDENT_UNIT = /^(?:r?(?:em|ex|cap|ch|ic|lh)|(?:[sld]?v|cq)(?:[whib]|min|max))$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const shiftSpan = (offset: number, span: { readonly start: number; readonly end: number }) => ({ start: offset + span.start, end: offset + span.end });

const untypedRangeFindings = (node: AtRule | Declaration, { nodes, offset, context, isTyped }: { readonly nodes: readonly ComponentValue[]; readonly offset: number; readonly context: string; readonly isTyped: (prop: string) => boolean }): readonly TypedFinding[] =>
    Values.styleReads(nodes, { rangeOnly: true, includeGuarded: true }).flatMap((ref) => (isTyped(ref.name) ? [] : [{ node, message: 'untyped' as const, args: [ref.name, context] as const, span: shiftSpan(offset, ref) }]));

const AT_RULE_HANDLERS: Record.ReadonlyRecord<string, (atRule: AtRule, ctx: { readonly resolved: ReturnType<typeof Sheet.resolve>; readonly isTyped: (prop: string) => boolean }) => readonly TypedFinding[]> = {
    property: (atRule, { resolved }) =>
        Option.toArray(
            Option.gen(function* () {
                const propName = yield* Sheet.propertyName(atRule);
                const registration = yield* resolved.getTypedProperty(propName).pipe(Option.filter(({ isTyped }) => isTyped));
                const initialDecl = yield* Array.findFirst(Sheet.ruleDeclarations(atRule), (decl) => /^initial-value$/iu.test(decl.prop));
                return { propName, allowsPercentage: Option.exists(registration.syntax, (text) => /<(?:length-)?percentage>/iu.test(text)), initialDecl };
            }),
        ).flatMap(({ propName, allowsPercentage, initialDecl }) =>
            Values.collect<{ readonly token: string; readonly start: number; readonly end: number }>(Values.parseDecl(initialDecl), (node) =>
                Values.matchNode(node, {
                    onFunction: (fn) => (/^var$/iu.test(fn.getName()) ? { emit: [{ token: fn.toString(), ...Values.span(fn) }], recurse: false } : {}),
                    onToken: (token) => ((isTokenDimension(token.value) && DEPENDENT_UNIT.test(token.value[4].unit)) || (isTokenPercentage(token.value) && !allowsPercentage) ? { emit: [{ token: token.value[1], ...Values.span(token) }], recurse: false } : {}),
                    onOther: () => ({}),
                }),
            ).map((hit) => ({ node: initialDecl, message: 'dependentInitialValue' as const, args: [hit.token, propName] as const, span: shiftSpan(Values.declarationOffset(initialDecl), hit) })),
        ),
    container: (atRule, { isTyped }) => (/style\(/iu.test(atRule.params) && (atRule.params.includes('<') || atRule.params.includes('>')) ? untypedRangeFindings(atRule, { nodes: Values.parse(atRule.params), offset: Values.atRuleParamOffset(atRule), context: '@container style() range query', isTyped }) : []),
    keyframes: (atRule, { isTyped }) => {
        const customDecls = (atRule.nodes ?? []).filter((child): child is Rule => child instanceof Rule).flatMap((stop) => Sheet.ruleDeclarations(stop).filter((decl) => decl.prop.startsWith('--')));
        return Record.toEntries(Array.groupBy(customDecls, (decl) => decl.prop)).flatMap(([prop, decls]) => {
            const [first] = decls;
            return !isTyped(prop) && decls.length >= 2 && new Set(decls.map((decl) => decl.value.trim())).size >= 2 && decls.some((decl) => Values.parseDecl(decl).some((item) => color(item) !== false || (isTokenNode(item) && isTokenNumeric(item.value))))
                ? [{ node: first, message: 'untyped' as const, args: [prop, '@keyframes'] as const, span: { start: 0, end: prop.length } }]
                : [];
        });
    },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireTypedProperty = defineRule({
    name: 'rasm/require-typed-property',
    messages: {
        untyped: (prop: string, context: string) => `Custom property "${prop}" used in ${context} requires a typed @property registration (syntax !== "*")`,
        dependentInitialValue: (token: string, prop: string) => `Invalid @property "${prop}" initial-value "${token}": must be computationally independent`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/@property' },
    primary: Schema.Literal(true),
    secondary: { registeredProperties: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey) },
    prepare: (_primary, secondary) => ({ isExternallyRegistered: Values.compileMatcher(secondary.registeredProperties ?? []) }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        const isTyped = (prop: string): boolean => config.isExternallyRegistered(prop) || Option.exists(resolved.getTypedProperty(prop), ({ isTyped: typed }) => typed);

        return [
            ...sheet.atRules.flatMap((atRule) => AT_RULE_HANDLERS[atRule.name.toLowerCase().replace(/^-[a-z]+-(?=keyframes$)/u, '')]?.(atRule, { resolved, isTyped }) ?? []),
            ...sheet.declarations.flatMap((declaration) => {
                const hasStyleRange = /style\(/iu.test(declaration.value) && (declaration.value.includes('<') || declaration.value.includes('>'));
                const lower = declaration.prop.toLowerCase();
                const isTransition = (lower === 'transition' || lower === 'transition-property') && declaration.value.includes('--');
                const offset = hasStyleRange || isTransition ? Values.declarationOffset(declaration) : 0;
                const hasRuleDiscrete = isTransition && declaration.parent !== undefined && 'nodes' in declaration.parent && Values.hasAllowDiscrete(Sheet.ruleDeclarations(declaration.parent));
                return [
                    ...(hasStyleRange ? untypedRangeFindings(declaration, { nodes: Values.parseDecl(declaration), offset, context: 'style() range query', isTyped }) : []),
                    ...(isTransition && !hasRuleDiscrete
                        ? parseCommaSeparatedListOfComponentValues(Values.tokenize(declaration.value)).flatMap((group) =>
                              group.some((item) => isTokenNode(item) && isTokenIdent(item.value) && /^allow-discrete$/iu.test(item.value[4].value))
                                  ? []
                                  : group.flatMap((item) =>
                                        isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value.startsWith('--') && !isTyped(item.value[4].value) ? [{ node: declaration, message: 'untyped' as const, args: [item.value[4].value, declaration.prop] as const, span: shiftSpan(offset, Values.span(item)) }] : [],
                                    ),
                          )
                        : []),
                ];
            }),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireTypedProperty };
