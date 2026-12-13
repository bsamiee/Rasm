import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Output = 'service' | 'context' | 'layer' | 'effect' | 'effect-context' | 'effect-layer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEMA_CLASSES = { Schema: ['Class', 'Opaque', 'TaggedClass'] };
const LAYER_CONSTRUCTORS = new Set(['effect', 'mock', 'succeed', 'sync']);
const LAYER_TRANSFORMS = new Set(['fresh', 'orDie', 'provide', 'provideMerge', 'tap', 'tapCause', 'tapError', 'updateService', 'withSpan']);
const EFFECT_TRANSFORMS = new Set(['annotateLogs', 'catchTag', 'mapError', 'onError', 'orDie', 'provide', 'provideService', 'tap', 'tapCause', 'tapError']);
const EFFECT_VALUES: Partial<Record<Output, Output>> = { service: 'effect', context: 'effect-context', layer: 'effect-layer' };
const LAYER_VALUES: Partial<Record<Output, Output>> = { 'effect-context': 'layer', 'effect-layer': 'layer', effect: 'layer', service: 'layer' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const imported = (sourceCode: SourceCode, node: ESTree.Node | null | undefined) => {
    const member = Members.of(sourceCode, node);
    return member !== undefined && (member.source === 'effect' || member.source === `effect/${member.module}` || member.source === `effect/rpc/${member.module}` || (member.source === 'effect/rpc' && member.module === 'RpcMiddleware')) ? member : undefined;
};

const isService = (sourceCode: SourceCode, node: ESTree.Node | undefined): boolean => {
    const expression = node?.type === 'VariableDeclarator' ? node.init : node?.type === 'ClassDeclaration' ? node.superClass : undefined;
    const member = imported(sourceCode, Nodes.head(expression));
    return expression?.type === 'CallExpression' && ((member?.module === 'Context' && (member.name === 'Service' || member.name === 'Reference')) || (member?.module === 'RpcMiddleware' && member.name === 'Service'));
};

const ownsLayer = (sourceCode: SourceCode, service: ESTree.Node, declaration: ESTree.Node | undefined): boolean => {
    const inspect = (held: ESTree.Node | null | undefined, trail: readonly ESTree.Node[]): Output | undefined => {
        const node = held === null || held === undefined ? undefined : Nodes.unwrap(held);
        const trace = (next: ESTree.Node | null | undefined) => inspect(next, node === undefined ? trail : [...trail, node]);
        const declared = (name: ESTree.Node) => Scopes.definition(Scopes.resolve(sourceCode, name))?.node;
        const body = Nodes.isCallable(node) ? node.body : undefined;
        const returns =
            body?.type === 'BlockStatement' && body.body.at(-1)?.type === 'ReturnStatement'
                ? Nodes.all(sourceCode, body, { matches: (child) => child.type === 'ReturnStatement', enters: (child) => !Nodes.isCallable(child) })
                : [];
        const fromBody = () => {
            const outputs = returns.map((returned) => (returned.type === 'ReturnStatement' ? trace(returned.argument) : undefined));
            return body?.type === 'BlockStatement' ? outputs.find((output) => outputs.every((other) => other === output)) : trace(body);
        };
        const isKey = (key: ESTree.Node | undefined) => key?.type === 'Identifier' && declared(key) === service;
        const apply = (call: ESTree.Node, input?: { readonly output: Output | undefined }): Output | undefined => {
            const callee = call.type === 'CallExpression' ? call.callee : call;
            const first = call.type === 'CallExpression' ? call.arguments[0] : undefined;
            const second = call.type === 'CallExpression' ? call.arguments[1] : undefined;
            const curried = callee.type === 'CallExpression' ? callee.arguments[0] : undefined;
            const member = imported(sourceCode, Nodes.head(callee));
            const before = () => (input === undefined ? trace(first) : input.output);
            const kept = () => (before() === 'layer' ? 'layer' : undefined);
            const formed = () => (isKey(curried ?? first) ? 'layer' : undefined);
            const rules: Partial<Record<string, () => Output | undefined>> = {
                Context: () =>
                    member?.name === 'make' && isKey(first)
                        ? 'context'
                        : member?.name === 'add'
                          ? isKey(input === undefined ? second : first) || before() === 'context'
                              ? 'context'
                              : undefined
                          : undefined,
                Effect: () => {
                    const value = member?.name === 'gen' || member?.name === 'fnUntraced' ? trace(first) : undefined;
                    const wrapped = value === undefined ? undefined : EFFECT_VALUES[value];
                    const mapped = member?.name === 'map' ? trace(input === undefined ? second : first) : undefined;
                    const carried = member?.name === 'succeed' ? trace(first) : mapped;
                    return member?.name === 'fnUntraced'
                        ? (call.type === 'CallExpression' ? call.arguments.slice(1) : []).reduce<Output | undefined>((output, step) => apply(step, { output }), wrapped)
                        : (wrapped ?? (carried === undefined ? undefined : EFFECT_VALUES[carried]) ?? (member?.name !== undefined && EFFECT_TRANSFORMS.has(member.name) ? before() : undefined));
                },
                Layer: () => {
                    const name = member?.name ?? '';
                    return LAYER_CONSTRUCTORS.has(name)
                        ? formed()
                        : LAYER_TRANSFORMS.has(name)
                          ? kept()
                          : name === 'merge' || name === 'mergeAll'
                            ? before() === 'layer' || (call.type === 'CallExpression' && call.arguments.some((argument) => trace(argument) === 'layer'))
                                ? 'layer'
                                : undefined
                            : LAYER_VALUES[before() ?? 'context'] === 'layer' &&
                                ((name === 'effectContext' && before() === 'effect-context') || (name === 'unwrap' && before() === 'effect-layer') || (name === 'effectDiscard' && (before() === 'effect' || before() === 'service')))
                              ? 'layer'
                              : undefined;
                },
                RpcMiddleware: () => (member?.name === 'layerClient' ? formed() : undefined),
            };
            return member === undefined ? (call.type === 'CallExpression' && callee.type === 'Identifier' ? trace(declared(callee)) : undefined) : rules[member.module]?.();
        };
        const stages = node?.type === 'CallExpression' ? Pipes.steps(sourceCode, node) : [];
        const [initial, ...rest] = stages;
        return node === undefined || trail.includes(node)
            ? undefined
            : initial !== undefined
              ? rest.reduce<Output | undefined>((output, stage) => apply(stage, { output }), trace(initial))
              : ({
                    VariableDeclarator: () => (node.type === 'VariableDeclarator' && node.parent.type === 'VariableDeclaration' && node.parent.kind === 'const' ? trace(node.init) : undefined),
                    Identifier: () => (isKey(node) ? 'service' : trace(declared(node))),
                    ArrowFunctionExpression: fromBody,
                    FunctionDeclaration: fromBody,
                    FunctionExpression: fromBody,
                    CallExpression: () => apply(node),
                } satisfies Partial<Record<ESTree.Node['type'], () => Output | undefined>>)[node.type]?.();
    };
    return inspect(declaration, []) === 'layer';
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report unrelated exports in one module',
    messages: { second: '`{{name}}` is a separate export from `{{first}}`, keep it private or give its concept an import path' },
    check: {
        Program: (_, { sourceCode }) => {
            const exported = new Map(Exports.list(sourceCode).map((item) => [item.name, item])).values().toArray();
            const isSchemaGroup = exported.every(({ declared }) => declared?.type === 'ClassDeclaration' && Members.is(sourceCode, Nodes.head(declared.superClass), SCHEMA_CLASSES));
            const owner = exported.find(({ declared }) => isService(sourceCode, declared)) ?? exported[0];
            const service = isService(sourceCode, owner?.declared) ? owner?.declared : undefined;
            return isSchemaGroup ? [] : exported.filter((item) => item !== owner && (service === undefined || !ownsLayer(sourceCode, service, item.declared))).map(({ name, node }) => ({ node, messageId: 'second', data: { name, first: owner?.name ?? name } }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
