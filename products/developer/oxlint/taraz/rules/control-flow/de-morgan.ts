import type { Comment, ESTree, Fixer, SourceCode, Token } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Fragment = { readonly code: string; readonly label: string };
type Negated = ESTree.UnaryExpression & { readonly argument: ESTree.LogicalExpression };

// --- [CONSTANTS] -----------------------------------------------------------------------

const INVERSE: Partial<Record<ESTree.BinaryOperator, ESTree.BinaryOperator>> = { '==': '!=', '!=': '==', '===': '!==', '!==': '===' };
const COMPARISONS = new Set<ESTree.BinaryOperator>(['<', '>', '<=', '>=', 'in', 'instanceof']);
const isBooleanParent = Nodes.is('ConditionalExpression', 'LogicalExpression', 'UnaryExpression');
const isControl = Nodes.is('DoWhileStatement', 'WhileStatement', 'ForStatement', 'IfStatement');
const isLoose = Nodes.is('LogicalExpression', 'BinaryExpression', 'AssignmentExpression', 'ArrowFunctionExpression', 'ConditionalExpression', 'SequenceExpression', 'YieldExpression', 'TSAsExpression', 'TSSatisfiesExpression');
const isTight = Nodes.is('AwaitExpression', 'BinaryExpression', 'UnaryExpression', 'TSAsExpression', 'TSSatisfiesExpression', 'TSTypeAssertion', 'TSNonNullExpression');

// --- [OPERATIONS] ----------------------------------------------------------------------

const isNot = (node: ESTree.Node): node is ESTree.UnaryExpression & { operator: '!' } => node.type === 'UnaryExpression' && node.operator === '!';

const hasNegation = (node: ESTree.Expression): boolean => (isNot(node) ? !isNot(node.argument) || hasNegation(node.argument.argument) : node.type === 'LogicalExpression' && (hasNegation(node.left) || hasNegation(node.right)));

const testsTruth = (node: ESTree.Expression): boolean => {
    const { parent } = node;
    return (
        (isControl(parent) && parent.test === node) ||
        isNot(parent) ||
        (parent.type === 'ConditionalExpression' && (parent.test === node || testsTruth(parent))) ||
        (parent.type === 'LogicalExpression' && parent.operator !== '??' && testsTruth(parent)) ||
        (parent.type === 'SequenceExpression' && (parent.expressions.at(-1) !== node || testsTruth(parent)))
    );
};

const mixed = (node: ESTree.Expression): boolean => node.type === 'LogicalExpression' && (node.start === node.parent.start || node.end === node.parent.end) && (node.operator !== '||' || mixed(node.left) || mixed(node.right));

const toggle = (node: ESTree.Expression, strip: boolean, value: string): string => {
    const literal = node.type === 'Literal' && typeof node.value === 'boolean' ? String(!node.value) : undefined;
    const positive = isNot(node) && (strip || isNot(node.argument)) ? value.slice(1) : undefined;
    return literal ?? positive ?? (isLoose(node) ? `!(${value})` : `!${value}`);
};

const trivia = (source: SourceCode, left: Comment | ESTree.Expression, right: Comment | ESTree.Expression): string => [...source.getTokensBetween(left, right), right].map((token, index, tokens) => source.text.slice(tokens[index - 1]?.end ?? left.end, token.start)).join('');

const preview = (source: SourceCode, node: ESTree.Expression, change?: Token, replacement = ''): string =>
    source
        .getTokens(node)
        .map((token, index, tokens) => {
            const prior = tokens[index - 1];
            const space = prior !== undefined && prior.end < token.start && prior.value !== '(' && token.value !== ')';
            return (space ? ' ' : '') + (token.start === change?.start ? replacement : source.getText(token));
        })
        .join('');

// --- [COMPOSITION] ---------------------------------------------------------------------

const Negation = {
    operand: (source: SourceCode, node: ESTree.Expression, strip: boolean) => {
        const inverse = node.type === 'BinaryExpression' ? INVERSE[node.operator] : undefined;
        const token = inverse !== undefined && node.type === 'BinaryExpression' ? source.getFirstTokenBetween(node.left, node.right, (part) => part.value === node.operator) : null;
        const changed = token === null ? undefined : { code: source.text.slice(node.start, token.start) + inverse + source.text.slice(token.end, node.end), label: preview(source, node, token, inverse) };
        return changed ?? { code: toggle(node, strip, source.getText(node)), label: toggle(node, strip, preview(source, node)).trimStart() };
    },
    split: (source: SourceCode, group: ESTree.LogicalExpression) => {
        const join = source.getFirstTokenBetween(group.left, group.right, (token) => token.value === group.operator);
        const before = join === null ? undefined : source.getTokenBefore(join)?.end;
        const after = join === null ? undefined : source.getTokenAfter(join)?.start;
        const target = group.operator === '&&' ? '||' : '&&';
        return join !== null && before !== undefined && after !== undefined
            ? {
                  before,
                  after,
                  code: source.text.slice(before, join.start) + target + source.text.slice(join.end, after),
                  label: (before < join.start ? ' ' : '') + target + (join.end < after ? ' ' : ''),
              }
            : undefined;
    },
    distribute: (source: SourceCode, node: ESTree.Expression, operator: ESTree.LogicalOperator, strip: boolean, start = node.start, end = node.end): Fragment => {
        const commented = start < node.start && (source.text.slice(start, node.start).includes('/') || source.text.slice(node.end, end).includes('/'));
        const join = node.type === 'LogicalExpression' && node.operator === operator ? Negation.split(source, node) : undefined;
        const chain = join !== undefined && node.type === 'LogicalExpression' ? Negation.join(Negation.distribute(source, node.left, operator, strip, node.start, join.before), join, Negation.distribute(source, node.right, operator, strip, join.after, node.end)) : undefined;
        const prefix = chain === undefined ? '!' : '';
        return commented
            ? {
                  code: prefix + source.text.slice(start, node.start) + (chain?.code ?? source.getText(node)) + source.text.slice(node.end, end),
                  label: `${prefix}(${chain?.label ?? preview(source, node)})`,
              }
            : (chain ?? Negation.operand(source, node, strip));
    },
    join: (left: Fragment, middle: Fragment, right: Fragment): Fragment => ({ code: left.code + middle.code + right.code, label: left.label + middle.label + right.label }),
    replacement: (source: SourceCode, node: Negated) => {
        const { argument, parent } = node;
        const { code, label } = Negation.distribute(source, argument, argument.operator, testsTruth(node));
        const comments = source.getCommentsInside(node);
        const [first] = comments;
        const last = comments.at(-1);
        const leading = first !== undefined && first.end <= argument.start ? source.getText(first) + trivia(source, first, argument) : '';
        const trailing = last !== undefined && last.start >= argument.end ? trivia(source, argument, last) + source.getText(last) : '';
        const prior = source.getTokenBefore(node);
        const statement = Nodes.closest(node, Nodes.is('ExpressionStatement'))?.start === node.start;
        const exported = prior?.value === 'default' && source.getTokenBefore(prior)?.value === 'export';
        const init = Nodes.closest(node, Nodes.is('ForStatement'))?.init;
        const wrap =
            isTight(parent) ||
            (parent.type === 'LogicalExpression' && (parent.operator === '??' || (parent.operator === '&&' && argument.operator === '&&'))) ||
            (init !== undefined && init !== null && Nodes.contains(init, node)) ||
            ((statement || prior?.value === '=>') && label.startsWith('{')) ||
            ((statement || exported) && /^(?:class|(?:async )?function)(?![$\p{ID_Continue}])/u.test(label)) ||
            (statement && /^let ?\[/u.test(label)) ||
            (prior !== null && ['return', 'throw', 'yield'].includes(prior.value) && /[\n\r\u2028\u2029]/u.test(leading));
        const joins = statement && prior !== null && prior.value !== ';' && prior.value !== '{' && (wrap || /^[([+\-/`<]/u.test(label));
        const newline = trailing !== '' && last?.type === 'Line' && (wrap || source.getTokenAfter(node, { includeComments: true })?.loc.start.line === node.loc.end.line || node.end === source.text.length) ? source.text.slice(last.end, source.getTokenAfter(last)?.start) : '';
        const space = prior?.end === node.start && (prior.type === 'Keyword' || prior.type === 'Identifier') && /^[$\\\p{ID_Continue}]/u.test(code);
        const value = leading + code + trailing + newline;
        const fixed = wrap ? `(${value})` : (space ? ' ' : '') + value;

        return { node, data: { original: preview(source, node), fixed: wrap ? `(${label})` : label }, fix: (fixer: Fixer) => (joins ? null : fixer.replaceText(node, fixed)) };
    },
};

const deMorgan = (operator: Exclude<ESTree.LogicalOperator, '??'>) => {
    const kind = operator === '&&' ? 'conjunction' : 'disjunction';
    const messageId = operator === '&&' ? 'convertNegatedConjunction' : 'convertNegatedDisjunction';
    return Rule.make(new URL(`no-negated-${kind}.md`, import.meta.url).href, {
        type: 'suggestion',
        description: `Distribute negation over a ${kind}`,
        messages: { [messageId]: `Replace negated ${kind} \`{{original}}\` with \`{{fixed}}\`` },
        fixable: 'code',
        schema: operator === '&&' ? [] : [{ type: 'object', properties: { enforceForMixedOperators: { type: 'boolean' } }, additionalProperties: false }],
        check: {
            [`UnaryExpression[operator="!"][argument.type="LogicalExpression"][argument.operator="${operator}"]`]: (node: Negated, { sourceCode, options: [option] }) => {
                const { argument, parent } = node;
                const enforce = typeof option === 'object' && option !== null && 'enforceForMixedOperators' in option && option['enforceForMixedOperators'] === true;
                const boolean = isControl(parent) || isBooleanParent(parent) || (parent.type === 'BinaryExpression' && (INVERSE[parent.operator] !== undefined || COMPARISONS.has(parent.operator))) || (parent.type === 'CallExpression' && Scopes.isGlobal(sourceCode, parent.callee, 'Boolean'));
                const eligible = operator === '&&' || enforce || (!mixed(argument.left) && !mixed(argument.right));
                return eligible && !isNot(parent) && (boolean || !hasNegation(argument)) ? [{ messageId, ...Negation.replacement(sourceCode, node) }] : [];
            },
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { deMorgan };
