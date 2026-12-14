import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ERRORS = { Cause: ['YieldableError'], Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] };
const UNIONS = { Schema: ['Union'] };
const CATCH_ALLS = { Schema: ['Any', 'Unknown', 'Void'] };
const UNREACHABLE = { Schema: ['Never'] };
const STEPS = { Schema: ['annotate', 'check', 'encodeKeys', 'mapFields'] };
const CHAINED = new Set(STEPS.Schema);
const STRUCTS = { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] };
const DATA = { Schema: [...STRUCTS.Schema, 'Array', 'Literal', 'Literals', 'NonEmptyArray', 'Record', 'TaggedUnion', 'Tuple', 'TupleWithRest', 'Union'] };
const OPAQUE = { Schema: ['Opaque'] };
const RECURSIVE = { Schema: ['suspend'] };
const BASES = { Data: ['Class', 'TaggedClass'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (sourceCode: SourceCode, input: ESTree.Node | undefined, visited: ReadonlySet<ESTree.Node> = new Set()): readonly ESTree.Node[] => {
    const listed = Scopes.origin(sourceCode, input, 'unescaped');
    return listed?.type === 'ArrayExpression' && !visited.has(listed) ? listed.elements.flatMap((node) => (node?.type === 'SpreadElement' ? alternatives(sourceCode, node.argument, new Set([...visited, listed])) : (node ?? []))) : [];
};
const isStep = (sourceCode: SourceCode, node: ESTree.Node): boolean => node.type === 'CallExpression' && Members.is(sourceCode, Nodes.head(node), STEPS);

const schemaCall = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): ESTree.CallExpression | undefined => {
    const subjectNode = node === null || node === undefined ? undefined : Nodes.unwrap(node);
    const call = subjectNode?.type === 'CallExpression' ? subjectNode : undefined;
    const [subject, ...rest] = Pipes.steps(sourceCode, call);
    const piped = subject !== undefined && rest.every((step) => isStep(sourceCode, step)) ? subject : undefined;
    const chained = call === undefined ? undefined : Pipes.method(sourceCode, call, CHAINED)?.subject;
    const applied = call !== undefined && isStep(sourceCode, call) ? call.arguments[0] : undefined;
    const inner = piped ?? chained ?? applied;
    return (call !== undefined && Members.is(sourceCode, call.callee, DATA) ? call : undefined) ?? (inner === undefined ? undefined : schemaCall(sourceCode, inner));
};

const names = (node: ESTree.Node): readonly { readonly node: ESTree.Node; readonly name: string }[] => (node.type === 'TSQualifiedName' ? [...names(node.left), { node: node.right, name: node.right.name }] : undefined) ?? (node.type === 'Identifier' ? [{ node, name: node.name }] : []);

// --- [COMPOSITION] ---------------------------------------------------------------------

const models = Rule.family(import.meta.url, {
    'error-class-name': {
        type: 'problem',
        description: 'Require the `Error` suffix on error classes',
        messages: { suffix: 'Error class `{{name}}` takes the suffix `Error`' },
        check: {
            ClassBody: ({ parent }, { sourceCode }) => {
                const id = Nodes.isClass(parent) ? parent.id : null;
                const base = Nodes.isClass(parent) && id !== null && !id.name.endsWith('Error') ? Nodes.head(Scopes.origin(sourceCode, Nodes.head(parent.superClass))) : undefined;
                const callee = base?.type === 'TSInstantiationExpression' ? base.expression : base;
                return id !== null && Members.is(sourceCode, callee, ERRORS) ? [{ node: id, messageId: 'suffix', data: { name: id.name } }] : [];
            },
        },
    },
    'no-catch-all-before-union-member': {
        type: 'problem',
        description: 'Report a schema accepting every value listed before other union members',
        messages: { shadowed: 'Place `{{name}}` after the specific schemas it prevents from decoding' },
        members: [
            [
                UNIONS,
                (member, { sourceCode }) => {
                    const [members, options] = Nodes.call(member)?.arguments ?? [];
                    const mode = Scopes.property(sourceCode, options, 'mode');
                    const known = Scopes.value(sourceCode, mode);
                    const anyOf = options === undefined || mode === null || (known !== undefined && (known.value === undefined || known.value === 'anyOf')) || Scopes.isGlobal(sourceCode, options, 'undefined');
                    const listed = anyOf && Members.isCore(sourceCode, member, UNIONS) ? alternatives(sourceCode, members) : [];
                    const last = listed.findLastIndex((node) => !Members.isCore(sourceCode, Scopes.origin(sourceCode, node), UNREACHABLE));
                    return last > 0 ? listed.slice(0, last).flatMap((node) => (Members.isCore(sourceCode, Scopes.origin(sourceCode, node), CATCH_ALLS) ? [{ node, messageId: 'shadowed', data: { name: sourceCode.getText(node) } }] : [])) : [];
                },
            ],
        ],
    },
    'no-redundant-schema-type': {
        type: 'problem',
        description: 'Report a duplicate schema type or a class that only forwards a struct to its owner',
        messages: {
            paired: 'Use `typeof {{name}}` directly and remove the redundant alias',
            forwarded: 'Declare the struct on `{{owner}}.{{name}}` directly and derive its input from `typeof {{owner}}.{{name}}.Type`',
        },
        members: [
            [
                OPAQUE,
                (use, { sourceCode }) => {
                    const factory = Nodes.call(use);
                    const schema = Nodes.call(factory);
                    const model = schema?.parent;
                    const self = factory?.typeArguments?.params[0];
                    const isSelf = self?.type === 'TSTypeReference' && Scopes.definition(Scopes.resolve(sourceCode, self.typeName))?.node === model;
                    const local = model?.type === 'ClassDeclaration' && model.superClass === schema && model.parent.type === 'Program' && model.body.body.length === 0 && model.decorators.length === 0 && (model.implements?.length ?? 0) === 0;
                    const subject = isSelf && local && factory?.typeArguments?.params.length === 1 ? schema.arguments[0] : undefined;
                    const struct = schemaCall(sourceCode, subject);
                    const binding =
                        subject !== undefined && local && struct !== undefined && Members.is(sourceCode, struct.callee, STRUCTS) && !Nodes.isSuspended(sourceCode, subject) && !Members.uses(sourceCode, RECURSIVE).some((child) => Nodes.contains(subject, child))
                            ? sourceCode.getDeclaredVariables(model).find(Scopes.isModuleLevel)
                            : undefined;
                    const reads = Scopes.reads(binding);
                    const [value, other] = reads.filter(({ parent }) => parent?.type !== 'TSTypeReference');
                    const field = value?.parent;
                    const owner = field?.type === 'PropertyDefinition' && field.static && field.readonly === true && field.value === value ? field.parent.parent : undefined;
                    const target = owner?.type === 'ClassDeclaration' ? owner : undefined;
                    const base = target?.superClass;
                    const baseArguments = target?.superTypeArguments;
                    const end = owner?.type === 'ClassDeclaration' && Nodes.is('ExportNamedDeclaration', 'ExportDefaultDeclaration')(owner.parent) ? owner.parent : owner;
                    const ordered = model?.type === 'ClassDeclaration' && end !== undefined && sourceCode.ast.body.some((statement, index, body) => statement === model && body.find((next, position) => index < position && !Nodes.is('TSTypeAliasDeclaration', 'TSInterfaceDeclaration', 'EmptyStatement')(next)) === end);
                    const safeBase = (base === undefined || base === null || Members.is(sourceCode, base, BASES)) && (baseArguments === null || baseArguments === undefined || !reads.some((read) => Nodes.contains(baseArguments, read)));
                    const position = owner?.type === 'ClassDeclaration' && field?.type === 'PropertyDefinition' ? owner.body.body.indexOf(field) : -1;
                    const moved =
                        ordered &&
                        safeBase &&
                        position >= 0 &&
                        owner?.type === 'ClassDeclaration' &&
                        owner.decorators.length === 0 &&
                        owner.body.body.every(
                            (entry, index) =>
                                (!('computed' in entry) || !entry.computed) && (!('decorators' in entry) || entry.decorators.length === 0) && (index >= position || (entry.type !== 'StaticBlock' && (entry.type !== 'PropertyDefinition' || !entry.static || entry.value === null || entry.value.type === 'Literal'))),
                        );
                    return moved &&
                        value !== undefined &&
                        other === undefined &&
                        owner.id !== null &&
                        binding !== undefined &&
                        Nodes.key(field) === binding.name &&
                        subject !== undefined &&
                        Scopes.references(sourceCode, subject).every(({ resolved, identifier }) => resolved === null || resolved.identifiers.some((declared) => Nodes.contains(subject, declared)) || Scopes.lookup(sourceCode.getScope(value), identifier.name) === resolved)
                        ? [{ node: value, messageId: 'forwarded' as const, data: { name: binding.name, owner: owner.id.name } }]
                        : [];
                },
            ],
        ],
        check: {
            TSTypeAliasDeclaration: (node, { sourceCode }) => {
                const annotation = node.typeAnnotation;
                const indexed = annotation.type === 'TSIndexedAccessType' && annotation.indexType.type === 'TSLiteralType' && Nodes.isLiteral(annotation.indexType.literal, 'Type') ? annotation.objectType : undefined;
                const queried = indexed?.type === 'TSParenthesizedType' ? indexed.typeAnnotation : (indexed ?? annotation);
                const query = queried.type === 'TSTypeQuery' ? queried.exprName : undefined;
                const path = query === undefined ? [] : names(query);
                const [root, field, ...tail] = indexed === undefined ? path.slice(0, -1) : path;
                const ownsType = path.length > 0 && (indexed !== undefined || path.at(-1)?.name === 'Type');
                const binding = root === undefined ? undefined : Scopes.resolve(sourceCode, root.node);
                const declaration = Scopes.definition(binding)?.node;
                const member = field === undefined || !Nodes.isClass(declaration) ? undefined : declaration.body.body.find((entry) => entry.type === 'PropertyDefinition' && entry.static && entry.readonly && Nodes.key(entry) === field.name);
                const fieldValue = member?.type === 'PropertyDefinition' ? member.value : undefined;
                const from = declaration?.type === 'VariableDeclarator' ? declaration.init : fieldValue;
                const schema = ownsType ? schemaCall(sourceCode, from) : undefined;
                const suffix = (member === undefined ? [field, ...tail] : tail).filter((part) => part !== undefined);
                const [projection] = suffix;
                const direct = suffix.length === 0;
                const fromFields = suffix.length === 2 && projection?.name === 'fields' && Members.is(sourceCode, schema?.callee, STRUCTS);
                const fromCases = suffix.length === 2 && projection?.name === 'cases' && Members.is(sourceCode, schema?.callee, { Schema: ['TaggedUnion'] });
                const privateType = node.parent.type !== 'ExportNamedDeclaration' && !node.declare && node.typeParameters === null && !Exports.has(sourceCode, node);
                const reads = privateType ? Scopes.reads(sourceCode.getDeclaredVariables(node)[0]) : [];
                const [site, other] = reads.filter((read) => !Nodes.contains(node, read) && Nodes.is('TSTypeReference', 'TSInterfaceHeritage', 'TSClassImplements')(read.parent));
                const replaceable = site?.parent?.type === 'TSTypeReference' && root !== undefined && Scopes.lookup(sourceCode.getScope(site), root.name) === binding;
                const local = privateType && !reads.some(({ parent }) => parent?.type === 'ExportSpecifier') && (site === undefined ? root?.name === node.id.name : replaceable && other === undefined);
                const explicit = indexed === undefined ? '' : '.Type';
                return local && schema !== undefined && query !== undefined && (direct || fromFields || fromCases) ? [{ node: annotation, messageId: 'paired', data: { name: sourceCode.getText(query) + explicit } }] : [];
            },
        },
    },
    'prefer-schema-tag': {
        type: 'suggestion',
        description: 'Derive a literal constructor default from its schema',
        messages: { tag: 'Schema.tag supplies the literal and its constructor default together. Keep any decoding default on the resulting schema' },
        members: [
            [
                { Schema: ['Literal'] },
                (member, { sourceCode }) => {
                    const literal = Nodes.call(member);
                    const value = literal?.arguments.length === 1 ? Scopes.value(sourceCode, literal.arguments[0])?.value : undefined;
                    const next = literal === undefined ? undefined : Pipes.next(sourceCode, literal);
                    const step = next !== undefined && Members.isCore(sourceCode, next.callee, { Schema: ['withDecodingDefaultKey'] }) ? Pipes.next(sourceCode, next.node) : next;
                    const effect = step?.rest.length === 1 && Members.isCore(sourceCode, step.callee, { Schema: ['withConstructorDefault'] }) ? step.rest[0] : undefined;
                    const fallback = effect?.type === 'CallExpression' && effect.arguments.length === 1 && Members.isCore(sourceCode, effect.callee, { Effect: ['succeed'] }) ? Scopes.value(sourceCode, effect.arguments[0])?.value : undefined;
                    return literal !== undefined && Members.isCore(sourceCode, member, { Schema: ['Literal'] }) && value !== undefined && value !== null && Object.is(value, fallback) ? [{ node: literal, messageId: 'tag' }] : [];
                },
            ],
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { models };
