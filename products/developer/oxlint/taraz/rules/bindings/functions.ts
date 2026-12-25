import type { ESTree, Fixer, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

const MATCHERS = { Match: ['fn', 'type', 'typeTags'] };
const COMPILED = {
    ...MATCHERS,
    Schema: /^(?:Array|Literals|NonEmptyArray|Record|Struct|StructWithRest|TaggedStruct|TaggedUnion|Tuple|TupleWithRest|Union|(?:decode|encode)(?:Keys|To)?|fromJsonString|to(?!Type$|Encoded$|Equivalence$|Codec|Iso)[A-Z]\w*)$/v,
    SqlSchema: ['findAll', 'findNonEmpty', 'findOne', 'findOneOption', 'void'],
};
const TRANSFORMS = { Schema: ['decode', 'decodeTo', 'encode', 'encodeKeys', 'encodeTo', 'toTaggedUnion'] };
const LAZY = new Set(['mapFields', 'memoize', 'suspend']);
const RUNNERS = /(?:^|[\/:])(?:test|vitest)$|^@jest\/globals$/v;
const MATCH_OPERATIONS = new Set(['exec', 'test']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const bindings = (scope: Scope): readonly Variable[] => [
    ...scope.variables.filter(
        ({ defs, identifiers }) =>
            identifiers.length > 0 &&
            defs.every(({ name, type }) => {
                const value = Nodes.match(name.parent, { VariableDeclarator: ({ id, init }) => (id === name ? init : undefined), AssignmentPattern: ({ left, right }) => (left === name ? right : undefined) });
                const init = value === null || value === undefined ? undefined : Nodes.unwrap(value);
                return type !== 'FunctionName' && type !== 'ClassName' && !Nodes.isCallable(init) && !Nodes.isClass(init);
            }),
    ),
    ...scope.childScopes.flatMap(bindings),
];
const label = ({ key }: ESTree.MethodDefinition): string => (key.type === 'PrivateIdentifier' ? `#${key.name}` : (Nodes.key(key.parent) ?? ''));
const repeated = <A, K>(items: readonly A[], key: (item: A) => K): IteratorObject<readonly A[]> =>
    Map.groupBy(items, key)
        .values()
        .filter((group) => group.length > 1);
const chained = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => {
    const outer = [Nodes.call(node.parent), node.parent].find((holder) => Pipes.steps(sourceCode, holder)[0] === node);
    return outer === undefined || outer === null ? node : chained(sourceCode, outer);
};

const isInitial = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const callback = Nodes.closest(node, Nodes.isCallable);
    const opened = callback?.parent;
    const holder = opened?.parent;
    const isService = opened?.type === 'CallExpression' && Members.is(sourceCode, opened.callee, { Effect: ['gen'] }) && (Nodes.key(holder) === 'make' || [Nodes.head(holder), Pipes.next(sourceCode, opened)?.callee].some((owner) => Members.is(sourceCode, owner, { Layer: /./v })));
    return callback === undefined || (isService && isInitial(sourceCode, callback));
};

const rebuilt = (sourceCode: SourceCode, node: ESTree.Node, callee: ESTree.Node) => {
    const callback = Nodes.closest(node, Nodes.isCallable);
    const isDeferred =
        Nodes.closest(node, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && (LAZY.has(Nodes.key(ancestor.callee) ?? '') || (callback !== undefined && Nodes.contains(ancestor, callback) && Members.is(sourceCode, Nodes.head(ancestor), { Schema: /./v })))) !== undefined;
    const name = Nodes.constant(node.parent)?.id;
    const declaration = node.parent?.parent;
    const statement = sourceCode.ast.body.find((held) => Nodes.contains(held, node));
    const isTested = sourceCode.ast.body.some((held) => held.type === 'ImportDeclaration' && RUNNERS.test(held.source.value));
    const isMovable =
        name?.type === 'Identifier' &&
        statement !== undefined &&
        declaration?.type === 'VariableDeclaration' &&
        declaration.declarations.length === 1 &&
        sourceCode.scopeManager.scopes.every(({ set, through }) => (set.get(name.name)?.identifiers ?? [name]).every((identifier) => identifier === name) && (set.has(name.name) || through.every(({ identifier, resolved }) => identifier.name !== name.name || resolved !== null))) &&
        Scopes.references(sourceCode, node).every(({ resolved }) => resolved === null || resolved.identifiers.every((identifier) => identifier.range[0] < statement.range[0] || Nodes.contains(node, identifier)));
    const to = isMovable ? (fixer: Fixer) => [Edits.remove(sourceCode, declaration), fixer.insertTextBefore(statement, `${sourceCode.getText(declaration)}\n`)] : undefined;
    return callback === undefined || isDeferred || isTested || isInitial(sourceCode, node) || !Scopes.isClosed(sourceCode, node) ? [] : [{ node, messageId: 'rebuilt' as const, data: { name: sourceCode.getText(callee) }, to }];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const functions = Rule.family(import.meta.url, {
    'no-duplicate-body': {
        type: 'suggestion',
        description: 'Find sibling functions that repeat a computation under different local names',
        messages: { duplicate: 'This repeats `{{name}}` on line {{line}}. Keep the computation in one implementation' },
        check: {
            Program: (_, { sourceCode }) => {
                const callables = sourceCode.scopeManager.scopes.flatMap((scope) => {
                    const fn = scope.block;
                    const callable = scope.type === 'function' && Nodes.isCallable(fn) && fn.body !== null ? fn : undefined;
                    const parent = callable?.parent;
                    const method = parent?.type === 'MethodDefinition' && parent.kind === 'method' && !parent.computed && parent.decorators.length === 0 && (parent.key.type === 'PrivateIdentifier' || parent.accessibility === 'private') ? parent : undefined;
                    const binding = Nodes.constant(parent)?.id;
                    const local = binding?.type === 'Identifier' && (binding.typeAnnotation ?? null) === null ? binding : undefined;
                    const declared = callable?.type === 'FunctionDeclaration' && callable.id !== null && scope.upper?.set.get(callable.id.name)?.defs.length === 1 ? callable.id : null;
                    const node = method?.key ?? local ?? declared;
                    const body = Nodes.returned(callable) ?? callable?.body ?? null;
                    const empty = (body?.type === 'BlockStatement' && body.body.length === 0) || (body?.type === 'ArrayExpression' && body.elements.length === 0) || (body?.type === 'ObjectExpression' && body.properties.length === 0);
                    const overloaded = method !== undefined && Nodes.isClass(scope.upper?.block) && scope.upper.block.body.body.some((member) => member.type === 'MethodDefinition' && member.value.body === null && !member.computed && member.static === method.static && label(member) === label(method));
                    const implicit = scope.through.some(({ identifier }) => identifier.name === 'eval' || identifier.name === 'arguments') || (scope.set.get('arguments')?.references.length ?? 0) > 0;
                    return node !== null && callable !== undefined && body !== null && !empty && !overloaded && !implicit && !Nodes.is('Literal', 'Identifier')(body) ? [{ scope, node, callable, method, parts: [callable.typeParameters, ...callable.params, callable.returnType, body].flatMap((part) => part ?? []) }] : [];
                });
                return repeated(callables, ({ scope }) => scope.upper)
                    .flatMap((siblings) =>
                        repeated(siblings, ({ scope, callable, method, parts }) => {
                            const locals = new Map(
                                bindings(scope).flatMap(({ identifiers, references }, position) =>
                                    [...identifiers, ...references.map(({ identifier }) => identifier)].flatMap((identifier) => {
                                        const { parent, range } = identifier;
                                        const property = parent.type === 'AssignmentPattern' && parent.left === identifier ? parent.parent : parent;
                                        return property.type === 'Property' && property.shorthand && property.key.range[0] === range[0] ? [] : [[range[0], position] as const];
                                    }),
                                ),
                            );
                            const tokens = parts.map((part) => sourceCode.getTokens(part));
                            return [callable.async, callable.generator, method?.static, callable.params.length, ...tokens.flatMap((held) => [held.length, ...held.flatMap(({ type, range, value }) => [type, locals.get(range[0]) ?? value])])].join('\0');
                        }),
                    )
                    .flatMap((peers) => {
                        const parsed = peers.map(({ node, method, parts }) => ({ node, method, nodes: parts.flatMap((part) => Nodes.all(sourceCode, part, { matches: () => true })) }));
                        const portable = parsed.filter(({ method, nodes }) => nodes.every((held) => held.type !== 'WithStatement' && (method !== undefined || (!Nodes.is('ThisExpression', 'Super')(held) && (held.type !== 'MetaProperty' || held.meta.name !== 'new')))));
                        return repeated(portable, ({ nodes }) => nodes.map(({ type }) => type).join());
                    })
                    .flatMap(([original, ...copies]) => copies.map(({ node }) => ({ node, messageId: 'duplicate' as const, data: original === undefined ? {} : { name: sourceCode.getText(original.node), line: original.node.loc.start.line } })))
                    .toArray();
            },
        },
    },
    'no-function-scoped-constant': {
        type: 'problem',
        description: 'Report a schema, query, matcher, or pattern built on every call though it reads nothing from its function',
        messages: { rebuilt: { fix: '`{{name}}` reads nothing from its function and is built again on each call, bind it at module or init scope' } },
        uses: COMPILED,
        member: (callee, { sourceCode }) => {
            const call = Nodes.call(callee);
            const applied = Nodes.call(call);
            const isTransform = Members.is(sourceCode, callee, TRANSFORMS);
            const steps = isTransform ? Pipes.steps(sourceCode, call?.parent) : [];
            const position = call === undefined ? -1 : steps.indexOf(call);
            const matcher = call !== undefined && Members.is(sourceCode, callee, MATCHERS) ? chained(sourceCode, applied ?? call) : call;
            const node = isTransform ? (applied ?? (position > 0 ? call : undefined)) : matcher;
            const isNested = node !== undefined && Nodes.closest(node, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && Members.is(sourceCode, Nodes.head(ancestor), COMPILED)) !== undefined;
            return node === undefined || isNested || steps.slice(0, Math.max(position, 0)).some((step) => !Scopes.isClosed(sourceCode, step)) ? [] : rebuilt(sourceCode, node, callee);
        },
        check: {
            ':matches(CallExpression, NewExpression)[arguments.length>0]:matches([callee.name="RegExp"], [callee.property.name="RegExp"], [callee.property.value="RegExp"])': (node: ESTree.CallExpression | ESTree.NewExpression, { sourceCode }) => {
                const [pattern, flags] = node.arguments;
                const options = flags === undefined ? '' : Scopes.value(sourceCode, flags)?.value;
                const uses = Scopes.bound(sourceCode, node);
                const isConfigured = [pattern, flags].some((argument) => argument !== undefined && Nodes.unwrap(argument).type === 'Identifier');
                const isStateless = typeof options === 'string' && !/[gy]/v.test(options) && typeof Scopes.value(sourceCode, pattern)?.value === 'string' && Scopes.isGlobal(sourceCode, node.callee, 'RegExp');
                const isMatched = (uses === undefined ? [node] : Scopes.reads(uses)).every(({ parent }) => parent?.type === 'MemberExpression' && MATCH_OPERATIONS.has(Nodes.key(parent) ?? '') && Nodes.call(parent) !== undefined);
                return isConfigured && isStateless && isMatched ? rebuilt(sourceCode, node, node.callee) : [];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { functions };
