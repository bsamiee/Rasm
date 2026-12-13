import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Output = 'service' | 'context' | 'layer' | 'effect' | 'effect-context' | 'effect-layer' | 'transport';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEMA_CLASSES = { Schema: ['Class', 'Opaque', 'TaggedClass'] };
const LAYER_CONSTRUCTORS = new Set(['effect', 'mock', 'succeed', 'sync']);
const LAYER_TRANSFORMS = new Set(['fresh', 'orDie', 'provide', 'provideMerge', 'tap', 'tapCause', 'tapError', 'updateService', 'withSpan']);
const EFFECT_TRANSFORMS = new Set(['annotateLogs', 'mapError', 'onError', 'orDie', 'provide', 'provideService', 'tap', 'tapCause', 'tapCauseIf', 'tapError']);
const EFFECT_PRODUCERS = new Set(['fnUntraced', 'gen', 'succeed']);
const EFFECT_VALUES: Partial<Record<Output, Output>> = { service: 'effect', context: 'effect-context', layer: 'effect-layer' };
const LAYER_VALUES = new Map<string, readonly Output[]>([
    ['effectContext', ['effect-context']],
    ['unwrap', ['effect-layer']],
    ['effectDiscard', ['effect', 'service']],
]);
const MCP_TRANSPORTS = new Set(['layerHttp', 'layerHttpRequestScoped', 'layerStdio']);
const FAMILIES = new Map([
    ['BrowserHost', 'effect/ui/html'],
    ['McpServer', 'effect/ai'],
    ['RpcMiddleware', 'effect/rpc'],
]);
const isReturn = Nodes.is('ReturnStatement');

// --- [OPERATIONS] ----------------------------------------------------------------------

const imported = (sourceCode: SourceCode, node: ESTree.Node | null | undefined) => {
    const member = Members.of(sourceCode, node);
    const module = member?.module ?? '';
    const family = FAMILIES.get(module) ?? 'effect';
    return member !== undefined && (member.source === family || member.source === `${family}/${module}`) ? member : undefined;
};

const isMcpTransport = (sourceCode: SourceCode, node: ESTree.Node | undefined): boolean => {
    const member = imported(sourceCode, node);
    return member?.module === 'McpServer' && MCP_TRANSPORTS.has(member.name);
};

const outputOf = (held: ESTree.Node | null | undefined, scope: { readonly sourceCode: SourceCode; readonly service: ESTree.Node }, trail: readonly ESTree.Node[] = []): Output | undefined => {
    const { sourceCode, service } = scope;
    const node = held === null || held === undefined ? undefined : Nodes.unwrap(held);
    const visited = node === undefined ? trail : [...trail, node];
    const trace = (next: ESTree.Node | null | undefined) => outputOf(next, scope, visited);
    const declared = (name: ESTree.Node) => Scopes.definition(Scopes.resolve(sourceCode, name))?.node;
    const isKey = (key: ESTree.Node | undefined) => key?.type === 'Identifier' && declared(key) === service;
    const body = Nodes.isCallable(node) ? node.body : undefined;
    const fromBody = () => {
        const annotation = Nodes.isCallable(node) ? node.returnType?.typeAnnotation : undefined;
        const carrier = annotation?.type === 'TSTypeReference' ? imported(sourceCode, annotation.typeName) : undefined;
        const success = annotation?.type === 'TSTypeReference' ? annotation.typeArguments?.params[0] : undefined;
        const declaresLayer = carrier?.module === 'Layer' && carrier.name === 'Layer' && success?.type === 'TSTypeReference' && isKey(success.typeName);
        const returned =
            body?.type === 'BlockStatement' && isReturn(body.body.at(-1))
                ? Nodes.all(sourceCode, body, { matches: isReturn, enters: (child) => !Nodes.isCallable(child) })
                      .filter(isReturn)
                      .map(({ argument }) => trace(argument))
                : [trace(body)];
        const [first, ...rest] = returned;
        const result = rest.every((output) => output === first) ? first : undefined;
        return declaresLayer ? 'layer' : result;
    };
    const apply = (call: ESTree.Node, input?: { readonly output: Output | undefined }): Output | undefined => {
        const callee = call.type === 'CallExpression' ? call.callee : call;
        const first = call.type === 'CallExpression' ? call.arguments[0] : undefined;
        const second = call.type === 'CallExpression' ? call.arguments[1] : undefined;
        const curried = callee.type === 'CallExpression' ? callee.arguments[0] : undefined;
        const member = imported(sourceCode, Nodes.head(callee));
        const name = member?.name ?? '';
        const before = () => (input === undefined ? trace(first) : input.output);
        const formed = () => (isKey(curried ?? first) ? 'layer' : undefined);
        const rules: Partial<Record<string, () => Output | undefined>> = {
            Context: () => ((name === 'make' && isKey(first)) || (name === 'add' && (isKey(input === undefined ? second : first) || before() === 'context')) ? 'context' : undefined),
            Effect: () => {
                const callback = input === undefined ? second : first;
                const produced = EFFECT_PRODUCERS.has(name) ? first : undefined;
                const result = trace(name === 'map' ? callback : produced);
                const wrapped = result === undefined ? undefined : EFFECT_VALUES[result];
                const value = EFFECT_TRANSFORMS.has(name) ? before() : wrapped;
                const generator = (name === 'gen' || name === 'fnUntraced') && Nodes.isCallable(first) && first.generator && first.body?.type === 'BlockStatement' ? first.body : undefined;
                const acquired = generator?.body
                    .flatMap((statement) => {
                        const expressions = statement.type === 'ExpressionStatement' ? [statement.expression] : [];
                        return statement.type === 'VariableDeclaration' ? statement.declarations.map(({ init }) => init) : expressions;
                    })
                    .some((expression) => {
                        const origin = expression?.type === 'YieldExpression' && expression.delegate ? trace(expression.argument) : undefined;
                        return origin === 'service' || origin === 'effect-context';
                    });
                const transport = name === 'map' && (result === 'transport' || isMcpTransport(sourceCode, callback)) && before() === 'effect';
                const continued = name === 'andThen' && before() === 'service';
                const forked = name === 'forkScoped' && before() === 'effect';
                const work = continued || forked || acquired === true ? 'effect' : undefined;
                const trailing = name === 'fnUntraced' && call.type === 'CallExpression' ? call.arguments.slice(1) : [];
                return trailing.reduce<Output | undefined>((output, step) => apply(step, { output }), transport ? 'effect-layer' : (value ?? work));
            },
            Layer: () => {
                const merged = name === 'merge' || name === 'mergeAll' || name === 'provideMerge';
                const inherited = (LAYER_TRANSFORMS.has(name) || merged) && before() === 'layer';
                const peer = merged && call.type === 'CallExpression' && call.arguments.some((argument) => trace(argument) === 'layer');
                const inputs = LAYER_VALUES.get(name);
                const output = inputs === undefined ? undefined : before();
                const built = name === 'build' && before() === 'layer' ? 'effect-context' : undefined;
                const producesLayer = (LAYER_CONSTRUCTORS.has(name) && formed() === 'layer') || inherited || peer || (output !== undefined && inputs?.includes(output) === true);
                return producesLayer ? 'layer' : built;
            },
            BrowserHost: () => (name === 'defineElement' && second?.type === 'MemberExpression' && isKey(second.object) ? 'layer' : undefined),
            McpServer: () => (isMcpTransport(sourceCode, callee) ? 'transport' : undefined),
            RpcMiddleware: () => (member?.name === 'layerClient' ? formed() : undefined),
        };
        const bound = member === undefined && callee.type === 'Identifier' ? declared(callee) : undefined;
        const local = bound?.type === 'VariableDeclarator' && bound.parent.type === 'VariableDeclaration' && bound.parent.kind === 'const' ? bound.init : undefined;
        const preserves = (step: ESTree.Node) => {
            const operation = imported(sourceCode, Nodes.head(step));
            return operation?.module === 'Effect' && EFFECT_TRANSFORMS.has(operation.name);
        };
        const [subject, ...steps] = Pipes.steps(sourceCode, Nodes.returned(local));
        const parameter = subject === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, subject));
        const forwards = Nodes.isCallable(local) && parameter?.type === 'Parameter' && parameter.name === local.params[0] && steps.every(preserves);
        const through = forwards || (local?.type === 'CallExpression' && preserves(local)) ? input?.output : undefined;
        const result = member === undefined ? undefined : rules[member.module]?.();
        return result ?? through ?? (call.type === 'CallExpression' ? trace(bound) : undefined);
    };
    const readers: Partial<Record<ESTree.Node['type'], () => Output | undefined>> = {
        VariableDeclarator: () => (node?.type === 'VariableDeclarator' && node.parent.type === 'VariableDeclaration' && node.parent.kind === 'const' ? trace(node.init) : undefined),
        Identifier: () => {
            const bound = node === undefined ? undefined : declared(node);
            return bound === service ? 'service' : trace(bound);
        },
        ArrowFunctionExpression: fromBody,
        FunctionDeclaration: fromBody,
        FunctionExpression: fromBody,
        CallExpression: () => {
            const [initial, ...rest] = Pipes.steps(sourceCode, node);
            const direct = initial === undefined && node !== undefined ? apply(node) : undefined;
            return initial === undefined ? direct : rest.reduce<Output | undefined>((output, stage) => apply(stage, { output }), trace(initial));
        },
    };
    return node === undefined || trail.includes(node) ? undefined : readers[node.type]?.();
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report unrelated exports in one module',
    messages: { second: '`{{name}}` is a separate export from `{{first}}`, keep it private or give its concept an import path' },
    check: {
        Program: (_, { sourceCode }) => {
            const exported = new Map(Exports.list(sourceCode).map((item) => [item.name, item])).values().toArray();
            const [first, second] = exported;
            const isSchemaGroup = second !== undefined && exported.every(({ declared }) => declared?.type === 'ClassDeclaration' && Members.is(sourceCode, Nodes.head(declared.superClass), SCHEMA_CLASSES));
            const primary =
                second === undefined || isSchemaGroup
                    ? undefined
                    : exported.find(({ declared }) => {
                          const extendsClass = declared?.type === 'ClassDeclaration' ? declared.superClass : undefined;
                          const expression = declared?.type === 'VariableDeclarator' ? declared.init : extendsClass;
                          const member = imported(sourceCode, Nodes.head(expression));
                          return expression?.type === 'CallExpression' && ((member?.module === 'Context' && (member.name === 'Service' || member.name === 'Reference')) || (member?.module === 'RpcMiddleware' && member.name === 'Service'));
                      });
            const owner = primary ?? first;
            const service = primary?.declared;
            return second === undefined || isSchemaGroup ? [] : exported.filter((item) => item !== owner && (service === undefined || outputOf(item.declared, { sourceCode, service }) !== 'layer')).map(({ name, node }) => ({ node, messageId: 'second', data: { name, first: owner?.name ?? name } }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
