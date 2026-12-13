import { crc32 } from 'node:zlib';
import type { Scope, Variable } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDuplicateBody = Rule.make(import.meta.url, {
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
                        const overloaded = method !== undefined && overloads.some((member) => member.static === method.static && (member.key.type === 'PrivateIdentifier' ? node.type === 'PrivateIdentifier' && node.name === member.key.name : node.type !== 'PrivateIdentifier' && Nodes.key(member) === Nodes.key(method)));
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDuplicateBody };
