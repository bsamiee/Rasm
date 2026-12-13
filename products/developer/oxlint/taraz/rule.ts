import { posix } from 'node:path';
import type { Context, CreateRule, DiagnosticData, ESTree, FixFn, RuleMeta, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import manifest from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Finding<M extends string> = {
    readonly node: ESTree.Node;
    readonly messageId: M;
    readonly data?: DiagnosticData;
    readonly fix?: FixFn | undefined;
    readonly suggest?: readonly { readonly messageId: M; readonly data?: DiagnosticData; readonly fix: FixFn }[];
};
type Findings<M extends string> = readonly (Finding<M> | Findings<M>)[];
type Handler<N, M extends string> = { check(node: N, context: Context): Findings<M> }['check'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASSIGNMENT = Nodes.precedence({ type: 'AssignmentExpression' });
const EXPONENT = Nodes.precedence({ type: 'BinaryExpression', operator: '**' });
const MIXED = Nodes.precedence({ type: 'LogicalExpression', operator: '&&' }) + 1;
const SIDES: Partial<Record<ESTree.BinaryOperator | ESTree.LogicalOperator, readonly [left: number, right: number]>> = { '**': [Nodes.precedence({ type: 'UpdateExpression' }), EXPONENT], '??': [MIXED, MIXED] };
const ROOT = new URL('.', import.meta.url).pathname;
const PAGES = new URL(`blob/${manifest.name}@${manifest.version}/${manifest.repository.directory}/`, manifest.repository.url.replace(/^git\+(?<origin>.+)\.git$/u, '$<origin>/'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const flatten = <M extends string>(findings: Findings<M>): readonly Finding<M>[] => findings.flatMap((held) => ('node' in held ? held : flatten(held)));

const tight = (_parent: ESTree.Node, _node: ESTree.Node, own: number): number => own;

const sides = (parent: ESTree.Node, node: ESTree.Node, own: number): number => {
    const isOperation = parent.type === 'BinaryExpression' || parent.type === 'LogicalExpression';
    const [left, right] = (isOperation ? SIDES[parent.operator] : undefined) ?? [own, own + 1];
    return isOperation && parent.left === node ? left : right;
};

const SLOTS: Partial<Record<ESTree.Node['type'], (parent: ESTree.Node, node: ESTree.Node, own: number) => number>> = {
    MemberExpression: (parent, node, own) => (parent.type === 'MemberExpression' && parent.object === node ? own : ASSIGNMENT),
    CallExpression: (parent, node, own) => (parent.type === 'CallExpression' && parent.callee === node ? own : ASSIGNMENT),
    NewExpression: (parent, node, own) => (parent.type === 'NewExpression' && parent.callee === node ? own + 1 : ASSIGNMENT),
    TaggedTemplateExpression: (parent, node, own) => (parent.type === 'TaggedTemplateExpression' && parent.tag === node ? own : ASSIGNMENT),
    ConditionalExpression: (parent, node, own) => (parent.type === 'ConditionalExpression' && parent.test === node ? own + 1 : ASSIGNMENT),
    BinaryExpression: sides,
    LogicalExpression: sides,
    AwaitExpression: tight,
    TSAsExpression: tight,
    TSInstantiationExpression: tight,
    TSNonNullExpression: tight,
    TSSatisfiesExpression: tight,
    TSTypeAssertion: tight,
    UnaryExpression: tight,
    UpdateExpression: tight,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rule = {
    make: <const M extends Readonly<Record<string, string>>>(
        url: string,
        {
            check,
            description,
            ...meta
        }: Required<Pick<RuleMeta, 'type'>> &
            Pick<RuleMeta, 'defaultOptions' | 'fixable' | 'hasSuggestions' | 'schema'> & {
                readonly description: string;
                readonly messages: M;
                readonly check: { readonly [K in ESTree.Node['type'] as K | `${K}:exit`]?: Handler<ESTree.Node & { readonly type: K }, keyof M & string> } & Readonly<Record<string, Handler<ESTree.Node, keyof M & string> | undefined>>;
            },
    ): Readonly<Record<string, CreateRule>> => {
        const { dir, name } = posix.parse(posix.relative(ROOT, new URL(url).pathname));
        return {
            [name]: {
                meta: { ...meta, docs: { description, url: new URL(`${dir}/${name}.md`, PAGES).href } },
                create: (context) =>
                    Object.fromEntries(
                        Object.entries<Handler<ESTree.Node, keyof M & string> | undefined>(check).flatMap(([selector, handler]) =>
                            handler === undefined
                                ? []
                                : [
                                      [
                                          selector,
                                          (node: ESTree.Node) =>
                                              Map.groupBy(flatten(handler(node, context)), (finding) => finding.node)
                                                  .values()
                                                  .flatMap((group) => new Map(group.map((finding) => [finding.messageId, finding])).values())
                                                  .forEach(({ fix, suggest, ...finding }) => context.report({ ...finding, ...(fix === undefined ? {} : { fix }), suggest: suggest === undefined ? null : [...suggest] })),
                                      ] as const,
                                  ],
                        ),
                    ),
            },
        };
    },
    operand: (sourceCode: SourceCode, replacement: ESTree.Node | string, within = ASSIGNMENT): string => {
        const text = typeof replacement === 'string' ? replacement : sourceCode.getText(replacement);
        const level = typeof replacement === 'string' ? ASSIGNMENT : Nodes.precedence(replacement);
        return level < within ? `(${text})` : text;
    },
    wrap: (sourceCode: SourceCode, node: ESTree.Node, replacement: ESTree.Node | string): string => {
        const { parent } = node;
        const isBlock = typeof replacement !== 'string' && replacement.type === 'ObjectExpression' && ((parent?.type === 'ArrowFunctionExpression' && parent.body === node) || parent?.type === 'ExpressionStatement');
        const slot = parent === null ? undefined : SLOTS[parent.type]?.(parent, node, Nodes.precedence(parent));
        const within = isBlock ? Number.POSITIVE_INFINITY : (slot ?? ASSIGNMENT);
        return Rule.operand(sourceCode, replacement, Nodes.isParenthesized(sourceCode, node) ? 0 : within);
    },
    replace:
        (sourceCode: SourceCode, node: ESTree.Node, replacement: ESTree.Node | string): FixFn =>
        (fixer) =>
            fixer.replaceText(node, Rule.wrap(sourceCode, node, replacement)),
    inline:
        (sourceCode: SourceCode, declarator: ESTree.VariableDeclarator, use: ESTree.Node): FixFn =>
        (fixer) => {
            const { init, parent } = declarator;
            const after = sourceCode.getTokenAfter(declarator);
            const before = sourceCode.getTokenBefore(declarator);
            const isOnly = parent.type === 'VariableDeclaration' && parent.declarations.length === 1;
            const isShorthand = use.parent?.type === 'Property' && use.parent.shorthand && use.parent.value === use;
            const removed = isOnly ? fixer.remove(parent) : fixer.removeRange(after?.value === ',' ? [declarator.range[0], after.range[1]] : [before?.range[0] ?? declarator.range[0], declarator.range[1]]);
            return init === null ? null : [removed, isShorthand ? fixer.insertTextAfter(use, `: ${Rule.operand(sourceCode, init)}`) : fixer.replaceText(use, Rule.wrap(sourceCode, use, init))];
        },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rule };
