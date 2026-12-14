import type { ESTree, SourceCode } from '@oxlint/plugins';
import { type Expression, parseExpressionAt } from 'acorn';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';

// --- [TYPES] ---------------------------------------------------------------------------

type Captures = Readonly<Record<string, ESTree.Node>>;
type Matcher = (sourceCode: SourceCode, value: unknown, held: Captures) => Captures | undefined;
type Syntax = { readonly type: string; readonly start: number; readonly end: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DERIVED = new Set(['end', 'raw', 'start', 'type']);
const parses = new Map<string, Expression>();
const matchers = new Map<string, Matcher>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSyntax = (value: unknown): value is Syntax => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string';
const read = (node: unknown, key: string): unknown => (isSyntax(node) ? Reflect.get(node, key) : undefined);
const name = (node: unknown): string | undefined => (isSyntax(node) && node.type === 'Identifier' ? String(read(node, 'name')) : undefined);
const refine =
    (holds: (sourceCode: SourceCode, node: ESTree.Node) => boolean): Matcher =>
    (sourceCode, value, held) =>
        Nodes.isNode(value) && holds(sourceCode, value) ? held : undefined;
const sequence =
    (matches: readonly Matcher[]): Matcher =>
    (sourceCode, values, held) =>
        Array.isArray(values) && values.length === matches.length ? matches.reduce<Captures | undefined>((captures, match, index) => (captures === undefined ? undefined : match(sourceCode, values[index], captures)), held) : undefined;

const capture = (pattern: Syntax): Matcher | undefined => {
    const label = name(pattern);
    return label?.startsWith('$') === true
        ? (sourceCode, value, held) => {
              const node = Nodes.isNode(value) && value.type !== 'SpreadElement' ? value : undefined;
              const bound = held[label];
              const repeated = node !== undefined && bound !== undefined && Scopes.same(sourceCode, bound, node) ? held : undefined;
              return node === undefined || bound !== undefined ? repeated : { ...held, [label]: node };
          }
        : undefined;
};

const global = (pattern: Syntax): Matcher | undefined => {
    const label = Templates.global(pattern);
    return label === undefined ? undefined : refine((sourceCode, node) => Scopes.isGlobal(sourceCode, node, label));
};

const member = (pattern: Syntax): Matcher | undefined => {
    const [module, operation] = Templates.member(pattern) ?? [];
    const selector = module === undefined || operation === undefined ? undefined : { [module]: [operation] };
    const inputs = pattern.type === 'CallExpression' ? compile(read(pattern, 'arguments')) : undefined;
    const applied: Matcher = (sourceCode, value, held) => {
        const stage = Nodes.isNode(value) ? (Pipes.steps(sourceCode, value).at(-1) ?? value) : undefined;
        const callee = Nodes.head(stage);
        const step = selector !== undefined && callee !== undefined && Members.isCore(sourceCode, callee, selector) ? Pipes.applied(sourceCode, callee) : undefined;
        const isWhole = step?.node === stage && (stage?.type !== 'CallExpression' || !stage.optional);
        return step !== undefined && isWhole ? inputs?.(sourceCode, step.subject === undefined ? [] : [step.subject, ...step.rest], held) : undefined;
    };
    const named = selector === undefined ? undefined : refine((sourceCode, node) => Members.isCore(sourceCode, node, selector));
    return selector === undefined || inputs === undefined ? named : applied;
};

const record = (pattern: Syntax): Matcher | undefined => {
    const fields = pattern.type === 'ObjectExpression' ? Templates.children(pattern).map(([, field]) => [name(read(field, 'key')) ?? '', compile(read(field, 'value'))] as const) : undefined;
    const values = fields === undefined ? undefined : sequence(fields.map(([, match]) => match));
    return fields === undefined
        ? undefined
        : (sourceCode, value, held) =>
              Nodes.isNode(value) && value.type === 'ObjectExpression' && value.properties.length === fields.length
                  ? values?.(
                        sourceCode,
                        fields.map(([key]) => Nodes.property(value, key)),
                        held,
                    )
                  : undefined;
};

const structure = (pattern: Syntax): Matcher => {
    const keys = Object.keys(pattern).filter((key) => !DERIVED.has(key));
    const label = read(pattern, 'computed') === false ? name(read(pattern, 'property')) : undefined;
    const fields = sequence(keys.map((key) => (key === 'property' && label !== undefined ? (_, value, held) => (name(value) === label ? held : undefined) : compile(read(pattern, key)))));
    return (sourceCode, value, held) =>
        Nodes.isNode(value) && value.type === pattern.type && (sourceCode.visitorKeys[value.type] ?? []).every((key) => key in pattern || [read(value, key) ?? []].flat().length === 0)
            ? fields(
                  sourceCode,
                  keys.map((key) => read(value, key)),
                  held,
              )
            : undefined;
};

const compile = (pattern: unknown): Matcher => {
    const list = Array.isArray(pattern) ? sequence(pattern.map(compile)) : undefined;
    const node = isSyntax(pattern) ? (capture(pattern) ?? global(pattern) ?? member(pattern) ?? record(pattern) ?? structure(pattern)) : undefined;
    return list ?? node ?? ((_, value, held) => (Object.is(pattern ?? null, value ?? null) ? held : undefined));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Templates = {
    parse: (text: string): Expression => parses.getOrInsertComputed(text, () => parseExpressionAt(text, 0, { ecmaVersion: 'latest', sourceType: 'module' })),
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
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Captures, type Syntax, Templates };
