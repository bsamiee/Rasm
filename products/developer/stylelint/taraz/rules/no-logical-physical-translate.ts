import { calc } from '@csstools/css-calc';
import { type ComponentValue, isFunctionNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenDimension, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Option, Predicate, Record } from 'effect';
import type { AtRule, Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSET_PROPS = new Set(['inset-inline', 'inset-inline-start', 'inset-inline-end']);
const INSET_KEYWORDS = new Set(['auto', 'initial', 'inherit', 'unset', 'revert', 'revert-layer']);
const INLINE_EDGE = /inline-(?:start|end)$/iu;
const TRANSLATE_FUNCTIONS = new Set(['translate', 'translatex', 'translate3d']);
const CONDITIONS = new Set(['media', 'supports', 'container']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const horizontal = (nodes: readonly ComponentValue[]): readonly ComponentValue[] =>
    Option.match(Array.head(Value.significant(nodes)), {
        onNone: Array.empty,
        onSome: (first) => (Value.isCall('if')(first) ? Value.branches(first).flatMap(({ value }) => horizontal(value)) : [first]),
    });

const TRANSLATIONS: Record.ReadonlyRecord<string, (decl: Declaration) => readonly { readonly nodes: readonly ComponentValue[]; readonly at: ComponentValue }[]> = {
    translate: (decl) => horizontal(Value.of(decl).nodes).map((node) => ({ nodes: [node], at: node })),
    transform: (decl) =>
        Value.collect(Value.of(decl).nodes, (node) =>
            isFunctionNode(node) && TRANSLATE_FUNCTIONS.has(node.getName().toLowerCase())
                ? {
                      emit: Array.head(Value.args(node)).pipe(
                          Option.map((nodes) => ({ nodes, at: node })),
                          Option.toArray,
                      ),
                      recurse: false,
                  }
                : {},
        ),
};

const shifts = (nodes: readonly ComponentValue[], test: (token: CSSToken) => boolean): boolean =>
    nodes.some((node) =>
        Value.match(node, {
            onFunction: (fn) => {
                const source = Value.isMath(fn) ? fn.toString() : undefined;
                const simplified = source === undefined ? undefined : calc(source, { rawPercentages: true });
                return shifts(simplified === undefined || simplified === source ? fn.value : Value.parse(simplified), test);
            },
            onBlock: (block) => shifts(block.value, test),
            onToken: ({ value }) => test(value),
            onOther: () => false,
        }),
    );

const INTENTS = [
    {
        holds: (rule: Rule): boolean => Option.exists(Selector.of(rule).resolved, (ast) => Selector.nodes(ast).some((node) => (selectorParser.isAttribute(node) || selectorParser.isClassName(node)) && Predicate.isString(node.value) && INLINE_EDGE.test(node.value))),
        moves: (nodes: readonly ComponentValue[], reads: readonly string[]): boolean => reads.length > 0 || shifts(nodes, (token) => (isTokenDimension(token) || isTokenPercentage(token)) && token[4].value !== 0),
    },
    {
        holds: (rule: Rule): boolean => Sheet.declarations(rule).some((decl) => INSET_PROPS.has(decl.prop.toLowerCase()) && Value.significant(Value.of(decl).nodes).some((node) => !Option.exists(Value.ident(node), (ident) => INSET_KEYWORDS.has(ident)))),
        moves: (nodes: readonly ComponentValue[]): boolean => shifts(nodes, (token) => isTokenPercentage(token) && token[4].value !== 0),
    },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLogicalPhysicalTranslate = LintRule.make(import.meta.url, {
    messages: {
        rejected: (selector: string, translation: string) => `Rule "${selector}" pairs logical inline placement with horizontal translation "${translation}", which ignores writing direction; add a :dir() override or a var() sign set under :dir()`,
    },
    options: {},
    check: ({ root, result, sheet }) => {
        const directed = [...new Set([...result.stylelint.referenceRoots.map(Sheet.index), sheet])].flatMap(({ rules }) =>
            rules
                .filter((rule) => Option.isSome(Selector.of(rule).direction))
                .flatMap((rule) => {
                    const ancestors = Sheet.ancestors(rule);
                    const parent = ancestors.find((node) => node.type === 'rule');
                    const refinesDirection = Option.exists(Selector.of(rule).ast, ({ nodes }) => nodes.every(({ nodes: parts }) => parts.length === 2 && parts.some(selectorParser.isNesting) && parts.some((part) => selectorParser.isPseudo(part) && Selector.pseudoName(part) === ':dir')));
                    const declarations = Sheet.declarations(rule).filter((decl) => Record.has(TRANSLATIONS, decl.prop.toLowerCase()) || Option.isSome(Sheet.customProperty(decl)));
                    const families =
                        refinesDirection && parent !== undefined
                            ? [Selector.of(parent).canonical]
                            : Selector.families(rule, (node) => (selectorParser.isPseudo(node) && Selector.pseudoName(node) === ':dir' && node.parent?.type === 'selector' && node.parent.parent?.type === 'root' ? Option.some({ wildcard: '', variant: node.value }) : Option.none())).map(({ family }) => family);
                    const scope = ancestors.flatMap((node) => (node.type === 'atrule' && node.name.toLowerCase() !== 'layer' ? [node] : []));
                    return families.flatMap((family) => declarations.map((decl) => ({ family, decl, scope })));
                }),
        );
        const overrides = Map.groupBy(
            directed.filter(({ decl }) => decl.root() === root),
            ({ family }) => family,
        );
        const variables = Map.groupBy(
            directed.flatMap((entry) => Option.toArray(Sheet.customProperty(entry.decl)).map((name) => ({ name, ...entry }))),
            ({ name }) => name,
        );
        return sheet.rules
            .filter((rule) => Option.isNone(Selector.of(rule).direction))
            .flatMap((rule) =>
                Option.toArray(Array.findFirst(INTENTS, (intent) => intent.holds(rule))).flatMap((intent) => {
                    const family = Selector.of(rule).canonical;
                    const ancestors = Sheet.ancestors(rule).filter((node) => node.type === 'atrule');
                    const inScope = ({ scope }: { readonly scope: readonly AtRule[] }): boolean => scope.every((guard) => ancestors.some((ancestor) => ancestor === guard || (CONDITIONS.has(guard.name.toLowerCase()) && ancestor.name.toLowerCase() === guard.name.toLowerCase() && ancestor.params === guard.params)));
                    const covered = overrides.get(family);
                    const declarations = Sheet.declarations(rule);
                    const local = Map.groupBy(declarations, (decl) => Option.getOrUndefined(Sheet.customProperty(decl)));
                    return declarations.flatMap((decl) => {
                        const property = decl.prop.toLowerCase();
                        const overridden = covered?.some((entry) => entry.decl.prop.toLowerCase() === property && (decl.important !== true || entry.decl.important === true) && inScope(entry)) === true;
                        return overridden
                            ? []
                            : Option.toArray(Record.get(TRANSLATIONS, property)).flatMap((translate) =>
                                  translate(decl).flatMap(({ nodes, at }) => {
                                      const reads = Value.reads(nodes, { kind: 'var', guarded: true, property: ({ name }) => [name] });
                                      return intent.moves(nodes, reads) &&
                                          !reads.some((name) => {
                                              const own = local.get(name);
                                              const winner = own?.findLast(({ important }) => important) ?? own?.at(-1);
                                              const numeric = winner !== undefined && ['number', 'length-percentage'].some((type) => Value.matches(result, type, Value.of(winner).nodes));
                                              return variables.get(name)?.some((entry) => inScope(entry) && (entry.family === family ? winner?.important !== true || entry.decl.important === true : !numeric && (entry.family === ':root' || (sheet.shadow && entry.family === ':host')))) === true;
                                          })
                                          ? [{ node: decl, message: 'rejected' as const, args: [rule.selector, at.toString()] as const, span: Value.of(decl).at(Value.span(at)) }]
                                          : [];
                                  }),
                              );
                    });
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLogicalPhysicalTranslate };
