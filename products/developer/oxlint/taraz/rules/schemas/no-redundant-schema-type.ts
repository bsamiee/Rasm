import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEPS = { Schema: ['annotate', 'check', 'encodeKeys', 'mapFields'] };
const CHAINED = new Set(STEPS.Schema);
const STRUCTS = { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] };
const DATA = { Schema: [...STRUCTS.Schema, 'Array', 'Literal', 'Literals', 'NonEmptyArray', 'Record', 'TaggedUnion', 'Tuple', 'TupleWithRest', 'Union'] };
const OPAQUE = { Schema: ['Opaque'] };
const RECURSIVE = { Schema: ['suspend'] };
const BASES = { Data: ['Class', 'TaggedClass'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const noRedundantSchemaType = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a duplicate schema type or a class that only forwards a struct to its owner',
    messages: {
        paired: 'Use `typeof {{name}}` directly and remove the redundant alias',
        forwarded: 'Declare the struct on `{{owner}}.{{name}}` directly and derive its input from `typeof {{owner}}.{{name}}.Type`',
    },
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
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, OPAQUE).flatMap((use) => {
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
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRedundantSchemaType };
