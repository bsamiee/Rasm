import { type ComponentValue, isFunctionNode, isSimpleBlockNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenDimension, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Option, Predicate } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTION = new Set([':dir']);
const INSET_PROPS = ['inset-inline', 'inset-inline-start', 'inset-inline-end'];
const INSET_KEYWORDS = new Set(['auto', 'initial', 'inherit', 'unset', 'revert', 'revert-layer']);
const INLINE_EDGE = /inline-(?:start|end)$/iu;
const TRANSLATIONS = ['translate', 'transform'];
const TRANSLATE_FUNCTIONS = new Set(['translate', 'translatex', 'translate3d']);
const CONDITIONS = new Set(['media', 'supports', 'container']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const horizontal = (nodes: readonly ComponentValue[]): readonly ComponentValue[] => {
    const [first] = Value.significant(nodes);
    return isFunctionNode(first) && Value.isCall('if')(first) ? Value.branches(first).flatMap(({ value }) => horizontal(value)) : Array.fromNullishOr(first);
};

const translations = (decl: Declaration): readonly { readonly nodes: readonly ComponentValue[]; readonly at: ComponentValue }[] =>
    Sheet.property(decl) === 'translate'
        ? horizontal(Value.of(decl).nodes).map((node) => ({ nodes: [node], at: node }))
        : Value.calls(Value.of(decl).nodes)
              .filter((call) => TRANSLATE_FUNCTIONS.has(Value.callee(call) ?? ''))
              .flatMap((call) =>
                  Value.args(call)
                      .slice(0, 1)
                      .map((nodes) => ({ nodes, at: call })),
              );

const shifts = (nodes: readonly ComponentValue[], test: (token: CSSToken) => boolean): boolean =>
    nodes.some((node) => {
        const [simplified, ...rest] = Value.isMath(node) ? Value.simplify([node], { rawPercentages: true }) : [];
        const reduced = simplified !== undefined && rest.length === 0 && simplified.toString() !== node.toString() ? simplified : node;
        return isFunctionNode(reduced) || isSimpleBlockNode(reduced) ? shifts(reduced.value, test) : isTokenNode(reduced) && test(reduced.value);
    });

const isPlaced = (selector: Selector): boolean => Option.exists(selector.resolved, (ast) => Selector.nodes(ast).some((node) => (selectorParser.isAttribute(node) || selectorParser.isClassName(node)) && Predicate.isString(node.value) && INLINE_EDGE.test(node.value)));

const isInset = (decl: Declaration): boolean => INSET_PROPS.includes(Sheet.property(decl)) && Value.significant(Value.of(decl).nodes).some((node) => !Option.exists(Value.ident(node), (ident) => INSET_KEYWORDS.has(ident)));

const directed = (sheet: Sheet) =>
    sheet.rules
        .filter((rule) => Option.isSome(Selector.of(rule).direction))
        .flatMap((rule) => {
            const parent = Sheet.ancestors(rule).find((node) => node.type === 'rule');
            const refinesDirection = Option.exists(Selector.of(rule).ast, (ast) => ast.every((parts) => parts.length === 2 && parts.some(selectorParser.isNesting) && parts.some((part) => Selector.isPseudo(part, DIRECTION))));
            const families =
                refinesDirection && parent !== undefined
                    ? [Selector.of(parent).canonical]
                    : Selector.of(rule)
                          .families((node) => (Selector.isPseudo(node, DIRECTION) && selectorParser.isRoot(node.parent?.parent) ? Option.some({ wildcard: '', variant: node.value }) : Option.none()))
                          .map(({ family }) => family);
            const scope = Sheet.guards(rule).filter(({ name }) => name.toLowerCase() !== 'layer');
            const overrides = Sheet.declarations(rule).filter((decl) => TRANSLATIONS.includes(Sheet.property(decl)) || Sheet.isCustom(decl));
            return families.flatMap((family) => overrides.map((decl) => ({ family, decl, property: Sheet.property(decl), scope })));
        });

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLogicalPhysicalTranslate = LintRule.make(import.meta.url, {
    messages: {
        rejected: (selector: string, translation: string) => `Rule "${selector}" pairs logical inline placement with horizontal translation "${translation}", which ignores writing direction; add a :dir() override or a var() sign set under :dir()`,
    },
    options: {},
    check: ({ root, lexer, sheet, references, found }) => {
        const translated = Map.groupBy(sheet.declared(...TRANSLATIONS), ({ parent }) => parent);
        const overrides = Map.groupBy(translated.size === 0 ? [] : [...references, sheet].flatMap(directed), ({ property }) => property);
        return sheet.rules
            .filter((rule) => translated.has(rule) && Option.isNone(Selector.of(rule).direction))
            .flatMap((rule) => {
                const placed = isPlaced(Selector.of(rule));
                const declarations = Sheet.declarations(rule);
                const family = Selector.of(rule).canonical;
                const guards = Sheet.guards(rule);
                const inScope = ({ scope }: { readonly scope: readonly AtRule[] }): boolean => scope.every((guard) => guards.some((held) => held === guard || (CONDITIONS.has(guard.name.toLowerCase()) && held.name.toLowerCase() === guard.name.toLowerCase() && held.params === guard.params)));
                const outranks = (entry: Declaration, held: Declaration | undefined): boolean => held?.important !== true || entry.important === true;
                const signed = (name: string): boolean => {
                    const own = Sheet.winner(declarations.filter((decl) => Sheet.property(decl) === name));
                    const numeric = own !== undefined && ['number', 'length-percentage'].some((type) => Value.matches(lexer, type, Value.of(own).nodes));
                    return overrides.get(name)?.some((entry) => inScope(entry) && (entry.family === family ? outranks(entry.decl, own) : !numeric && (entry.family === ':root' || (sheet.shadow && entry.family === ':host')))) === true;
                };
                const moves = (nodes: readonly ComponentValue[], reads: readonly string[]): boolean => (placed && reads.length > 0) || shifts(nodes, (token) => (isTokenPercentage(token) || (placed && isTokenDimension(token))) && token[4].value !== 0);
                return placed || declarations.some(isInset)
                    ? (translated.get(rule) ?? [])
                          .filter((decl) => overrides.get(Sheet.property(decl))?.some((entry) => entry.decl.root() === root && entry.family === family && outranks(entry.decl, decl) && inScope(entry)) !== true)
                          .flatMap((decl) =>
                              translations(decl).flatMap(({ nodes, at }) => {
                                  const reads = Value.reads(nodes, { kind: 'var', guarded: true, property: ({ name }) => [name] });
                                  return moves(nodes, reads) && !reads.some(signed) ? [found('rejected', Value.of(decl).at(Value.span(at)), rule.selector, at.toString())] : [];
                              }),
                          )
                    : [];
            });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLogicalPhysicalTranslate };
