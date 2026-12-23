import type { ESTree, Fixer, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import type { Captures } from '#/ast/templates';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

const ERRORS = { Cause: ['YieldableError'], Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] };
const CATCH_ALLS = { Schema: ['Any', 'Unknown', 'Void'] };
const UNREACHABLE = { Schema: ['Never'] };
const STEPS = { Schema: ['annotate', 'check', 'encodeKeys', 'mapFields'] };
const CHAINED = new Set(STEPS.Schema);
const STRUCTS = { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] };
const DATA = { Schema: [...STRUCTS.Schema, 'Array', 'Literal', 'Literals', 'NonEmptyArray', 'Record', 'TaggedUnion', 'Tuple', 'TupleWithRest', 'Union'] };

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

const isStated = ({ $tag }: Captures, sourceCode: SourceCode): boolean => (Scopes.value(sourceCode, $tag)?.value ?? undefined) !== undefined;

const names = (node: ESTree.Node): readonly { readonly node: ESTree.Node; readonly name: string }[] => (node.type === 'TSQualifiedName' ? [...names(node.left), { node: node.right, name: node.right.name }] : undefined) ?? (node.type === 'Identifier' ? [{ node, name: node.name }] : []);

// --- [COMPOSITION] ---------------------------------------------------------------------

const models = Rule.family(import.meta.url, {
    'error-class-name': {
        type: 'problem',
        description: 'Require the `Error` suffix on error classes',
        messages: { suffix: { suggest: 'Error class `{{name}}` takes the suffix `Error`' } },
        check: {
            ClassBody: ({ parent }, { sourceCode }) => {
                const id = Nodes.isClass(parent) ? parent.id : null;
                const base = Nodes.isClass(parent) && id !== null && !id.name.endsWith('Error') ? Nodes.head(Scopes.origin(sourceCode, Nodes.head(parent.superClass))) : undefined;
                const callee = base?.type === 'TSInstantiationExpression' ? base.expression : base;
                return id !== null && Members.is(sourceCode, callee, ERRORS)
                    ? [{ node: id, messageId: 'suffix', data: { name: id.name }, to: Exports.has(sourceCode, parent) ? undefined : (fixer: Fixer) => [fixer.insertTextAfter(id, 'Error'), ...sourceCode.getDeclaredVariables(parent).flatMap((variable) => Edits.rename(variable, `${id.name}Error`))] }]
                    : [];
            },
        },
    },
    'no-catch-all-before-union-member': {
        type: 'problem',
        description: 'Report a schema accepting every value listed before other union members',
        messages: { shadowed: { suggest: 'Place `{{name}}` after the specific schemas it prevents from decoding' } },
        uses: { Schema: ['Union'] },
        member: (member, { sourceCode }) => {
            const [members, options] = Nodes.call(member)?.arguments ?? [];
            const mode = Scopes.property(sourceCode, options, 'mode');
            const known = Scopes.value(sourceCode, mode);
            const anyOf = mode === null || (known !== undefined && (known.value === undefined || known.value === 'anyOf'));
            const listed = anyOf ? alternatives(sourceCode, members) : [];
            const last = listed.findLastIndex((node) => !Members.is(sourceCode, Scopes.origin(sourceCode, node), UNREACHABLE));
            return last > 0
                ? listed
                      .slice(0, last)
                      .flatMap((node, position) =>
                          Members.is(sourceCode, Scopes.origin(sourceCode, node), CATCH_ALLS)
                              ? [{ node, messageId: 'shadowed', data: { name: sourceCode.getText(node) }, to: (fixer: Fixer) => listed.slice(position, last + 1).map((held, index, moved) => fixer.replaceText(held, sourceCode.getText(moved[index + 1] ?? node))) }]
                              : [],
                      )
                : [];
        },
    },
    'no-hidden-schema-class': {
        type: 'problem',
        description: 'Report a private schema class an exported class holds as a static',
        messages: { hidden: 'Consumers cannot name private class `{{name}}` through static `{{key}}`. Export `{{name}}`, or declare a schema value when it has no members or brand' },
        uses: { Schema: ['Class', 'Error', 'Opaque', 'TaggedClass', 'TaggedError'] },
        member: (use, { sourceCode }) => {
            const schema = Nodes.call(Nodes.call(use));
            const model = schema?.parent;
            const hidden = model?.type === 'ClassDeclaration' && model.superClass === schema && !Exports.has(sourceCode, model) ? model : undefined;
            return hidden === undefined
                ? []
                : Exports.members(sourceCode).flatMap(({ key, node, value }) => (node.type === 'PropertyDefinition' && node.static && Scopes.definition(Scopes.resolve(sourceCode, value))?.node === hidden ? [{ node: value, messageId: 'hidden', data: { key: key ?? '', name: sourceCode.getText(value) } }] : []));
        },
    },
    'no-redundant-schema-type': {
        type: 'problem',
        description: 'Report a private alias for the decoded type of a schema',
        messages: { paired: { fix: 'Use `typeof {{name}}` directly and remove the redundant alias' } },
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
                const name = query === undefined ? '' : sourceCode.getText(query) + (indexed === undefined ? '' : '.Type');
                return local && schema !== undefined && query !== undefined && (direct || fromFields || fromCases)
                    ? [{ node: annotation, messageId: 'paired', data: { name }, to: site === undefined || sourceCode.getCommentsBefore(node).length > 0 ? undefined : (fixer: Fixer) => [Edits.remove(sourceCode, node), fixer.replaceText(site.parent ?? site, `typeof ${name}`)] }]
                    : [];
            },
        },
    },
    'prefer-schema-tag': {
        type: 'suggestion',
        description: 'Derive a literal constructor default from its schema',
        messages: { tag: { fix: '`Schema.tag` supplies the literal and its constructor default together. Keep any decoding default on the resulting schema' } },
        templates: [
            { messageId: 'tag', from: 'Schema.withConstructorDefault(Schema.Literal($tag), Effect.succeed($tag))', to: 'Schema.tag($tag)', when: isStated },
            { messageId: 'tag', from: 'Schema.withConstructorDefault(Schema.withDecodingDefaultKey(Schema.Literal($tag), $default), Effect.succeed($tag))', to: 'Schema.withDecodingDefaultKey(Schema.tag($tag), $default)', when: isStated },
            { messageId: 'tag', from: 'Schema.withConstructorDefault(Schema.withDecodingDefaultKey(Schema.Literal($tag), $default, $options), Effect.succeed($tag))', to: 'Schema.withDecodingDefaultKey(Schema.tag($tag), $default, $options)', when: isStated },
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { models };
