import { crc32 } from 'node:zlib';
import type { ESTree, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MATCHERS = { Match: ['fn', 'type', 'typeTags'] };
const COMPILED = {
    ...MATCHERS,
    Schema: /^(?:Array|Literals|NonEmptyArray|Record|Struct|StructWithRest|TaggedStruct|TaggedUnion|Tuple|TupleWithRest|Union|asserts|fromJsonString|is|(?:decode|encode)\w*|to[A-Z]\w*)$/u,
    SqlSchema: ['findAll', 'findNonEmpty', 'findOne', 'findOneOption', 'void'],
};
const SCHEMA = { Schema: /./u };
const TRANSFORMS = { Schema: ['decode', 'decodeTo', 'encode', 'encodeKeys', 'encodeTo', 'toTaggedUnion'] };
const INIT = { Effect: ['gen'] };
const LAYERS = { Layer: /./u };
const LAZY = new Set(['memoize', 'suspend']);
const MATCH_OPERATIONS = new Set(['exec', 'test']);
const REGEXP_CALL = ['CallExpression', 'NewExpression'].flatMap((node) => ['name', 'property.name', 'property.value'].map((key) => `${node}[callee.${key}="RegExp"]`)).join(', ');

// --- [OPERATIONS] ----------------------------------------------------------------------

const bindings = (scope: Scope): readonly Variable[] => [
    ...scope.variables.filter(
        ({ defs, identifiers }) =>
            identifiers.length > 0 &&
            defs.every(({ node, name, type }) => {
                const value = (node.type === 'VariableDeclarator' && node.id === name ? node.init : undefined) ?? (name.parent.type === 'AssignmentPattern' && name.parent.left === name ? name.parent.right : undefined);
                const init = value === undefined ? undefined : Nodes.unwrap(value);
                return type !== 'FunctionName' && type !== 'ClassName' && !Nodes.isCallable(init) && !Nodes.isClass(init);
            }),
    ),
    ...scope.childScopes.flatMap(bindings),
];
const chained = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => {
    const outer = [Nodes.call(node.parent), node.parent].find((holder) => Pipes.steps(sourceCode, holder)[0] === node);
    return outer === undefined || outer === null ? node : chained(sourceCode, outer);
};

const canReuse = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const enclosing = Nodes.closest(node, Nodes.isCallable);
    const opened = enclosing?.parent;
    const holder = opened?.parent;
    const isInit =
        opened?.type === 'CallExpression' &&
        Members.is(sourceCode, opened.callee, INIT) &&
        Nodes.closest(opened, Nodes.isCallable) === undefined &&
        ((holder?.type === 'Property' && Nodes.key(holder) === 'make') || Members.is(sourceCode, Nodes.head(holder), LAYERS) || Members.is(sourceCode, Pipes.next(sourceCode, opened)?.callee, LAYERS));
    return (
        enclosing !== undefined &&
        !isInit &&
        Nodes.closest(node, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && (LAZY.has(Nodes.key(ancestor.callee) ?? '') || (Nodes.contains(ancestor, enclosing) && (Nodes.key(ancestor.callee) === 'mapFields' || Members.is(sourceCode, Nodes.head(ancestor), SCHEMA))))) ===
            undefined &&
        Scopes.isClosed(sourceCode, node)
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const functions = Rule.family(import.meta.url, {
    'no-duplicate-body': {
        type: 'suggestion',
        description: 'Find sibling functions that repeat a computation under different local names',
        messages: { duplicate: 'This repeats `{{name}}` on line {{line}}. Keep the computation in one implementation' },
        check: {
            Program: (_, { sourceCode }) => {
                const symbols = new Map<string, number>();
                const atom = (value: string) => symbols.getOrInsertComputed(value, () => symbols.size + 1);
                const functions = sourceCode.scopeManager.scopes.flatMap((scope) => {
                    const fn = scope.block;
                    const callable = scope.type === 'function' && Nodes.isCallable(fn) && fn.body !== null ? fn : undefined;
                    const parent = callable?.parent;
                    const method = parent?.type === 'MethodDefinition' && parent.kind === 'method' && !parent.computed && parent.decorators.length === 0 && (parent.key.type === 'PrivateIdentifier' || parent.accessibility === 'private') ? parent : undefined;
                    const local = parent?.type === 'VariableDeclarator' && parent.id.type === 'Identifier' && (parent.id.typeAnnotation ?? null) === null && parent.parent.type === 'VariableDeclaration' && parent.parent.kind === 'const' ? parent.id : undefined;
                    const declared = callable?.type === 'FunctionDeclaration' && callable.id !== null && scope.upper?.set.get(callable.id.name)?.defs.length === 1 ? callable.id : null;
                    const node = method?.key ?? local ?? declared;
                    const body = Nodes.returned(callable) ?? callable?.body ?? null;
                    const empty = (body?.type === 'BlockStatement' && body.body.length === 0) || (body?.type === 'ArrayExpression' && body.elements.length === 0) || (body?.type === 'ObjectExpression' && body.properties.length === 0);
                    return node !== null && callable !== undefined && body !== null && !empty && !Nodes.is('Literal', 'Identifier')(body) ? [{ scope, node, callable, body, method }] : [];
                });
                return Map.groupBy(functions, ({ scope }) => scope.upper)
                    .entries()
                    .filter(([, group]) => group.length > 1)
                    .flatMap(([owner, group]) => {
                        const overloads = Nodes.isClass(owner?.block) ? owner.block.body.body.flatMap((member) => (member.type === 'MethodDefinition' && member.value.body === null && !member.computed ? [member] : [])) : [];
                        const candidates = group.flatMap(({ scope, node, callable, body, method }) => {
                            const overloaded =
                                method !== undefined && overloads.some((member) => member.static === method.static && (member.key.type === 'PrivateIdentifier' ? node.type === 'PrivateIdentifier' && node.name === member.key.name : node.type !== 'PrivateIdentifier' && Nodes.key(member) === Nodes.key(method)));
                            const implicit = scope.through.some(({ identifier }) => identifier.name === 'eval' || identifier.name === 'arguments') || (scope.set.get('arguments')?.references.length ?? 0) > 0;
                            return overloaded || implicit ? [] : [{ scope, node, callable, body, method }];
                        });
                        return Map.groupBy(
                            candidates.map(({ scope, node, callable, body, method }) => {
                                const parts = [callable.typeParameters, ...callable.params, callable.returnType, body].flatMap((part) => (part === undefined || part === null ? [] : [{ part, tokens: sourceCode.getTokens(part) }]));
                                const locals = new Map(
                                    bindings(scope).flatMap(({ identifiers, references }, position) =>
                                        [...identifiers, ...references.map(({ identifier }) => identifier)].flatMap((identifier) => {
                                            const { parent, range } = identifier;
                                            const property = parent.type === 'AssignmentPattern' && parent.left === identifier ? parent.parent : parent;
                                            return property.type === 'Property' && property.shorthand && property.key.range[0] === range[0] ? [] : [[range[0], -position - 1] as const];
                                        }),
                                    ),
                                );
                                const fingerprint = [
                                    Number(callable.async),
                                    Number(callable.generator),
                                    method === undefined ? -1 : Number(method.static),
                                    callable.params.length,
                                    ...parts.flatMap(({ tokens }) => [tokens.length, ...tokens.flatMap(({ type, range, value }) => [atom(type), locals.get(range[0]) ?? atom(value)])]),
                                ];
                                return { node, method, parts, fingerprint, hash: crc32(Uint32Array.from(fingerprint)) };
                            }),
                            ({ hash }) => hash,
                        )
                            .values()
                            .filter((peers) => peers.length > 1)
                            .flatMap((peers) => {
                                const parsed = peers.flatMap(({ node, method, parts, fingerprint }) => {
                                    const syntax = parts.map(({ part, tokens }) => ({ nodes: Nodes.all(sourceCode, part, { matches: () => true }), tokens }));
                                    const ownsContext = syntax.every(({ nodes }) => nodes.every((held) => held.type !== 'WithStatement' && (method !== undefined || (!Nodes.is('ThisExpression', 'Super')(held) && (held.type !== 'MetaProperty' || held.meta.name !== 'new')))));
                                    const shape = [
                                        fingerprint.length,
                                        ...fingerprint,
                                        ...syntax.flatMap(({ nodes, tokens }) => {
                                            const starts = new Map(tokens.map(({ range }, position) => [range[0], position]));
                                            const ends = new Map(tokens.map(({ range }, position) => [range[1], position]));
                                            return [nodes.length, ...nodes.flatMap(({ type, range }) => [atom(type), starts.get(range[0]) ?? -1, ends.get(range[1]) ?? -1])];
                                        }),
                                    ];
                                    return ownsContext ? [{ node, shape }] : [];
                                });
                                return parsed.flatMap(({ node, shape }, index) => {
                                    const original = parsed.find((other, at) => at < index && other.shape.length === shape.length && other.shape.every((token, offset) => token === shape[offset]));
                                    return original === undefined ? [] : [{ node, messageId: 'duplicate' as const, data: { name: sourceCode.getText(original.node), line: original.node.loc.start.line } }];
                                });
                            });
                    })
                    .toArray();
            },
        },
    },
    'no-function-scoped-constant': {
        type: 'problem',
        description: 'Report a schema, decoder, query, matcher, or pattern compiled on every call though it reads nothing from its function, outside layer and service construction',
        messages: {
            rebuilt: '`{{name}}` reads nothing from its function and compiles again on each call, bind it at module or init scope',
        },
        check: {
            Program: (_, { sourceCode }) => {
                const found = Members.uses(sourceCode, COMPILED).flatMap((callee) => {
                    const call = Nodes.call(callee);
                    const isTransform = Members.is(sourceCode, callee, TRANSFORMS);
                    const applied = Nodes.call(call);
                    const steps = isTransform ? Pipes.steps(sourceCode, call?.parent) : [];
                    const position = call === undefined ? -1 : steps.indexOf(call);
                    const matched = call !== undefined && Members.is(sourceCode, callee, MATCHERS) ? chained(sourceCode, applied ?? call) : call;
                    const node = isTransform ? (applied ?? call) : matched;
                    return node === undefined || (isTransform && applied === undefined && position < 1) ? [] : [{ node, callee, preceding: steps.slice(0, position) }];
                });
                const compiled = new Set(found.map(({ node }) => node));
                return found.flatMap(({ node, callee, preceding }) => {
                    const isNested = Nodes.closest(node, (ancestor): ancestor is ESTree.Node => compiled.has(ancestor)) !== undefined;
                    return isNested || !canReuse(sourceCode, node) || preceding.some((step) => !Scopes.isClosed(sourceCode, step)) ? [] : [{ node, messageId: 'rebuilt', data: { name: sourceCode.getText(callee) } }];
                });
            },
            [REGEXP_CALL]: (node: ESTree.CallExpression | ESTree.NewExpression, { sourceCode }) => {
                const {
                    callee,
                    arguments: [pattern, flags],
                } = node;
                const options = flags === undefined ? '' : Scopes.value(sourceCode, flags)?.value;
                const declaration = node.parent.type === 'VariableDeclarator' && node.parent.init === node ? node.parent : undefined;
                const uses = declaration === undefined ? [node] : sourceCode.getDeclaredVariables(declaration).flatMap(Scopes.reads);
                const configured = [pattern, flags].some((argument) => argument !== undefined && Nodes.unwrap(argument).type === 'Identifier');
                return configured &&
                    typeof options === 'string' &&
                    !/[gy]/u.test(options) &&
                    typeof Scopes.value(sourceCode, pattern)?.value === 'string' &&
                    Scopes.isGlobal(sourceCode, callee, 'RegExp') &&
                    canReuse(sourceCode, node) &&
                    uses.length > 0 &&
                    uses.every((use) => {
                        const { parent } = use;
                        return parent?.type === 'MemberExpression' && parent.object === use && MATCH_OPERATIONS.has(Nodes.key(parent) ?? '') && Nodes.call(parent) !== undefined;
                    })
                    ? [{ node, messageId: 'rebuilt', data: { name: sourceCode.getText(callee) } }]
                    : [];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { functions };
