import { color } from '@csstools/css-color-parser';
import { isTokenNode, parseCommaSeparatedListOfComponentValues } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenIdent, isTokenNumeric, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Match, Option, Record, Schema } from 'effect';
import { type AtRule, type Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROPERTY_AT_RULE = /^property$/iu;
const CONTAINER_AT_RULE = /^container$/iu;
const KEYFRAMES_AT_RULE = /^(?:-[a-z]+-)?keyframes$/iu;
const PERCENTAGE_SYNTAX = /<(?:length-)?percentage>/iu;
const COMPUTATIONALLY_DEPENDENT_UNITS = new Set([...['', 'r'].flatMap((prefix) => ['em', 'ex', 'cap', 'ch', 'ic', 'lh'].map((unit) => `${prefix}${unit}`)), ...['v', 'sv', 'lv', 'dv', 'cq'].flatMap((prefix) => ['w', 'h', 'i', 'b', 'min', 'max'].map((axis) => `${prefix}${axis}`))]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireTypedProperty = defineRule({
    name: 'rasm/require-typed-property',
    messages: {
        untyped: (prop: string, context: string) => `Custom property "${prop}" used in ${context} requires a typed @property registration (syntax !== "*")`,
        dependentInitialValue: (token: string, prop: string) => `Invalid @property "${prop}" initial-value "${token}": must be computationally independent`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/@property' },
    primary: Schema.Literal(true),
    secondary: {
        registeredProperties: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({
        isExternallyRegistered: Values.compileMatcher(secondary.registeredProperties ?? []),
    }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        const isTyped = (prop: string): boolean => config.isExternallyRegistered(prop) || Option.exists(resolved.getTypedProperty(prop), ({ isTyped: typed }) => typed);

        const atRuleFindings = sheet.atRules.flatMap((atRule): readonly { readonly node: AtRule | Declaration; readonly message: 'untyped' | 'dependentInitialValue'; readonly args: readonly [string, string]; readonly span: { readonly start: number; readonly end: number } }[] =>
            Match.value(atRule.name).pipe(
                Match.when(
                    (name) => PROPERTY_AT_RULE.test(name),
                    () =>
                        Option.toArray(
                            Option.gen(function* () {
                                const propName = yield* Sheet.propertyName(atRule);
                                const registration = yield* resolved.getTypedProperty(propName).pipe(Option.filter(({ isTyped: typed }) => typed));
                                const initialDecl = yield* Array.findFirst(Sheet.ruleDeclarations(atRule), (decl) => (/^initial-value$/iu.test(decl.prop) ? Option.some(decl) : Option.none()));
                                return { propName, allowsPercentage: Option.exists(registration.syntax, (text) => PERCENTAGE_SYNTAX.test(text)), initialDecl };
                            }),
                        ).flatMap(({ propName, allowsPercentage, initialDecl }) => {
                            const offset = Values.declarationOffset(initialDecl);
                            return Values.collect<{ readonly token: string; readonly start: number; readonly end: number }>(Values.parseDecl(initialDecl), (node) =>
                                Values.matchNode(node, {
                                    onFunction: (fn) => (/^var$/iu.test(fn.getName()) ? { emit: [{ token: fn.toString(), ...Values.span(fn) }], recurse: false } : {}),
                                    onToken: (token) => {
                                        const isDependentDim = isTokenDimension(token.value) && COMPUTATIONALLY_DEPENDENT_UNITS.has(token.value[4].unit.toLowerCase());
                                        const isDisallowedPct = isTokenPercentage(token.value) && !allowsPercentage;
                                        return isDependentDim || isDisallowedPct ? { emit: [{ token: token.value[1], ...Values.span(token) }], recurse: false } : {};
                                    },
                                    onOther: () => ({}),
                                }),
                            ).map((hit) => ({ node: initialDecl, message: 'dependentInitialValue' as const, args: [hit.token, propName] as const, span: { start: offset + hit.start, end: offset + hit.end } }));
                        }),
                ),
                Match.when(
                    (name) => CONTAINER_AT_RULE.test(name) && /style\(/iu.test(atRule.params) && (atRule.params.includes('<') || atRule.params.includes('>')),
                    () => {
                        const offset = Values.atRuleParamOffset(atRule);
                        return Values.styleReads(Values.parse(atRule.params), { rangeOnly: true, includeGuarded: true })
                            .filter((ref) => !isTyped(ref.name))
                            .map((ref) => ({ node: atRule, message: 'untyped' as const, args: [ref.name, '@container style() range query'] as const, span: { start: offset + ref.start, end: offset + ref.end } }));
                    },
                ),
                Match.when(
                    (name) => KEYFRAMES_AT_RULE.test(name),
                    () => {
                        const customDecls = (atRule.nodes ?? []).filter((child): child is Rule => child instanceof Rule).flatMap((stop) => Sheet.ruleDeclarations(stop).filter((decl) => decl.prop.startsWith('--')));
                        return Record.toEntries(Array.groupBy(customDecls, (decl) => decl.prop)).flatMap(([prop, decls]) => {
                            const eligible = !isTyped(prop) && decls.length >= 2 && new Set(decls.map((decl) => decl.value.trim())).size >= 2;
                            const interpolable = eligible && decls.some((decl) => Values.parseDecl(decl).some((item) => color(item) !== false || (isTokenNode(item) && isTokenNumeric(item.value))));
                            const [first] = decls;
                            return interpolable ? [{ node: first, message: 'untyped' as const, args: [prop, '@keyframes'] as const, span: { start: 0, end: prop.length } }] : [];
                        });
                    },
                ),
                Match.orElse(() => []),
            ),
        );

        const declFindings = sheet.declarations.flatMap((declaration) => {
            const hasStyleRange = /style\(/iu.test(declaration.value) && (declaration.value.includes('<') || declaration.value.includes('>'));
            const lower = declaration.prop.toLowerCase();
            const isTransition = (lower === 'transition' || lower === 'transition-property') && declaration.value.includes('--');
            const offset = hasStyleRange || isTransition ? Values.declarationOffset(declaration) : 0;

            const rangeFindings = hasStyleRange
                ? Values.styleReads(Values.parseDecl(declaration), { rangeOnly: true, includeGuarded: true })
                      .filter((ref) => !isTyped(ref.name))
                      .map((ref) => ({ node: declaration, message: 'untyped' as const, args: [ref.name, 'style() range query'] as const, span: { start: offset + ref.start, end: offset + ref.end } }))
                : [];

            const hasRuleDiscrete = isTransition && declaration.parent !== undefined && 'nodes' in declaration.parent && Values.hasAllowDiscrete(Sheet.ruleDeclarations(declaration.parent));
            const transitionFindings =
                isTransition && !hasRuleDiscrete
                    ? parseCommaSeparatedListOfComponentValues(Values.tokenize(declaration.value))
                          .flatMap((group) =>
                              group.some((item) => isTokenNode(item) && isTokenIdent(item.value) && /^allow-discrete$/iu.test(item.value[4].value))
                                  ? []
                                  : group.flatMap((item) => (isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value.startsWith('--') ? [{ name: item.value[4].value, ...Values.span(item) }] : [])),
                          )
                          .filter((ref) => !isTyped(ref.name))
                          .map((ref) => ({ node: declaration, message: 'untyped' as const, args: [ref.name, declaration.prop] as const, span: { start: offset + ref.start, end: offset + ref.end } }))
                    : [];

            return [...rangeFindings, ...transitionFindings];
        });

        return [...atRuleFindings, ...declFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireTypedProperty };
