import type { ESTree, SourceCode } from '@oxlint/plugins';
import { type Expression, parseExpressionAt } from 'acorn';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';

// --- [TYPES] ---------------------------------------------------------------------------

type Captures = Readonly<Record<string, ESTree.Node>>;
type Matcher = (sourceCode: SourceCode, value: unknown, held: Captures) => Captures | undefined;
type Piece = { readonly start: number; readonly end: number; readonly text: string };
type Syntax = { readonly type: string; readonly start: number; readonly end: number; readonly operator?: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DERIVED = new Set(['end', 'raw', 'start', 'type']);
const parses = new Map<string, Expression>();
const matchers = new Map<string, Matcher>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSyntax = (value: unknown): value is Syntax => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string';
const read = (node: unknown, key: string): unknown => (isSyntax(node) ? Reflect.get(node, key) : undefined);
const name = (node: unknown): string | undefined => {
    const held = isSyntax(node) && node.type === 'Identifier' ? read(node, 'name') : undefined;
    return typeof held === 'string' ? held : undefined;
};
const refine =
    (holds: (sourceCode: SourceCode, node: ESTree.Node) => boolean): Matcher =>
    (sourceCode, value, held) =>
        Nodes.isNode(value) && holds(sourceCode, value) ? held : undefined;
const sequence =
    (matches: readonly Matcher[]): Matcher =>
    (sourceCode, values, held) =>
        Array.isArray(values) && values.length === matches.length ? matches.reduce<Captures | undefined>((captures, match, index) => (captures === undefined ? undefined : match(sourceCode, values[index], captures)), held) : undefined;

const FORMS: readonly ((pattern: Syntax) => Matcher | undefined)[] = [
    (pattern) => {
        const label = name(pattern);
        return label?.startsWith('$') === true
            ? (sourceCode, value, held) => {
                  const node = Nodes.isNode(value) && value.type !== 'SpreadElement' ? value : undefined;
                  const bound = held[label];
                  const repeated = node !== undefined && bound !== undefined && Scopes.same(sourceCode, bound, node) ? held : undefined;
                  return node === undefined || bound !== undefined ? repeated : { ...held, [label]: node };
              }
            : undefined;
    },
    (pattern) => {
        const label = Templates.global(pattern);
        return label === undefined ? undefined : refine((sourceCode, node) => Scopes.isGlobal(sourceCode, node, label));
    },
    (pattern) => {
        const [module, operation] = Templates.member(pattern) ?? [];
        const selector = module === undefined || operation === undefined ? undefined : { [module]: [operation] };
        const inputs = pattern.type === 'CallExpression' ? compile(read(pattern, 'arguments')) : undefined;
        const named = selector === undefined ? undefined : refine((sourceCode, node) => Members.is(sourceCode, node, selector));
        return selector === undefined || inputs === undefined
            ? named
            : (sourceCode, value, held) => {
                  const stage = Nodes.isNode(value) ? (Pipes.steps(sourceCode, value).at(-1) ?? value) : undefined;
                  const callee = Nodes.head(stage);
                  const step = callee !== undefined && Members.is(sourceCode, callee, selector) ? Pipes.applied(sourceCode, callee) : undefined;
                  const isWhole = step?.node === stage && (stage?.type !== 'CallExpression' || !stage.optional);
                  return step !== undefined && isWhole ? inputs(sourceCode, step.subject === undefined ? [] : [step.subject, ...step.rest], held) : undefined;
              };
    },
    (pattern) => {
        const params = pattern.type === 'ArrowFunctionExpression' ? read(pattern, 'params') : undefined;
        const body = compile(read(pattern, 'body'));
        return Array.isArray(params) && params.length === 0
            ? (sourceCode, value, held) => {
                  const callable = Nodes.isNode(value) && Nodes.isCallable(value) && !value.async && !value.generator && value.params.every(({ type }) => type === 'Identifier') && Scopes.isUnread(sourceCode, value) ? value : undefined;
                  return callable === undefined ? undefined : body(sourceCode, Nodes.returned(callable), held);
              }
            : undefined;
    },
    (pattern) => {
        const fields = pattern.type === 'ObjectExpression' ? Templates.children(pattern).map(([, field]) => ({ key: name(read(field, 'key')) ?? '', match: compile(read(field, 'value')) })) : undefined;
        const values = sequence((fields ?? []).map(({ match }) => match));
        return fields === undefined
            ? undefined
            : (sourceCode, value, held) => {
                  const given = Nodes.isNode(value) && value.type === 'ObjectExpression' && value.properties.length === fields.length ? fields.map(({ key }) => Nodes.property(value, key)) : undefined;
                  return values(sourceCode, given, held);
              };
    },
    (pattern) => {
        const keys = Object.keys(pattern).filter((key) => !DERIVED.has(key));
        const label = read(pattern, 'computed') === false ? name(read(pattern, 'property')) : undefined;
        const fields = sequence(keys.map((key) => (key === 'property' && label !== undefined ? (_, value, held) => (name(value) === label ? held : undefined) : compile(read(pattern, key)))));
        return (sourceCode, value, held) => {
            const node = Nodes.isNode(value) && value.type === 'TSAsExpression' && Nodes.isConst(value.typeAnnotation) ? value.expression : value;
            const isShaped = Nodes.isNode(node) && node.type === pattern.type && (sourceCode.visitorKeys[node.type] ?? []).every((key) => key in pattern || [read(node, key) ?? []].flat().length === 0);
            return isShaped
                ? fields(
                      sourceCode,
                      keys.map((key) => read(node, key)),
                      held,
                  )
                : undefined;
        };
    },
];

const compile = (pattern: unknown): Matcher => {
    const list = Array.isArray(pattern) ? sequence(pattern.map(compile)) : undefined;
    const node = isSyntax(pattern)
        ? FORMS.values()
              .map((form) => form(pattern))
              .find((matcher) => matcher !== undefined)
        : undefined;
    return list ?? node ?? ((_, value, held) => (Object.is(pattern ?? null, value ?? null) ? held : undefined));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Templates = {
    parse: (text: string): Expression => parses.getOrInsertComputed(text, () => parseExpressionAt(text, 0, { ecmaVersion: 'latest', sourceType: 'module' })),
    call: (text: string) => {
        const syntax = Templates.parse(text);
        return syntax.type === 'CallExpression' ? syntax : undefined;
    },
    children: (node: Syntax): readonly (readonly [key: string, child: Syntax])[] =>
        Object.keys(node).flatMap((key) => {
            const value = read(node, key);
            return (Array.isArray(value) ? value : [value]).filter(isSyntax).map((child) => [key, child] as const);
        }),
    member: (pattern: Syntax): readonly [module: string, operation: string] | undefined => {
        const path = pattern.type === 'CallExpression' ? read(pattern, 'callee') : pattern;
        const module = name(read(path, 'object'));
        const operation = name(read(path, 'property'));
        return module !== undefined && operation !== undefined && /^[A-Z]/u.test(module) ? [module, operation] : undefined;
    },
    global: (pattern: Syntax): string | undefined => name(pattern) ?? (name(read(pattern, 'object')) === 'globalThis' ? name(read(pattern, 'property')) : undefined),
    root: (text: string): string => {
        const syntax = Templates.parse(text);
        return Templates.member(syntax)?.join('.') ?? syntax.type;
    },
    match: (sourceCode: SourceCode, text: string, node: ESTree.Node): Captures | undefined => matchers.getOrInsertComputed(text, () => compile(Templates.parse(text)))(sourceCode, node, {}),
    render: (text: string, replace: (node: Syntax, parent: Syntax | null, slot: string | undefined) => Piece | undefined): string => {
        const pieces = (node: Syntax, parent: Syntax | null, slot?: string): readonly Piece[] => {
            const piece = replace(node, parent, slot);
            return piece === undefined ? Templates.children(node).flatMap(([key, child]) => pieces(child, node, key)) : [piece];
        };
        return pieces(Templates.parse(text), null).reduceRight((rendered, { start, end, text: held }) => rendered.slice(0, start) + held + rendered.slice(end), text);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Captures, type Syntax, Templates };
