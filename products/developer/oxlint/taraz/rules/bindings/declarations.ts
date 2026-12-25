import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import type { ESTree, FixFn, Fixer, Scope, Variable } from '@oxlint/plugins';
import { type Edit, Edits } from '#/ast/edits';
import { Exports } from '#/ast/exports';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const TYPES: ReadonlySet<ESTree.Node['type']> = new Set(['ClassDeclaration', 'ClassExpression', 'TSEnumDeclaration', 'TSInferType', 'TSInterfaceDeclaration', 'TSMappedType', 'TSModuleDeclaration', 'TSTypeAliasDeclaration', 'TSTypeParameter']);
const CAMEL = /^[a-z][\dA-Za-z]*$/v;
const PASCAL = /^(?:[A-Z]|[A-Z][\dA-Z]*[a-z][\dA-Za-z]*)$/v;
const VALUES = { casing: 'camelCase or PascalCase', patterns: [CAMEL, PASCAL] };
const KINDS: readonly { readonly kind: string; readonly casing: string; readonly patterns: readonly RegExp[]; readonly holds: (variable: Variable) => boolean }[] = [
    { kind: 'type', casing: 'PascalCase', patterns: [/^[A-Z][\dA-Za-z]*$/v], holds: ({ defs }) => defs.every(({ node }) => TYPES.has(node.type)) },
    { kind: 'function', ...VALUES, holds: ({ defs }) => defs.some(({ node }) => node.type === 'FunctionDeclaration' || Nodes.isCallable(Nodes.constant(node)?.init)) },
    { kind: 'module value', casing: 'camelCase, PascalCase, or UPPER_SNAKE_CASE', patterns: [CAMEL, PASCAL, /^[A-Z][\dA-Z]*(?:_[\dA-Z]+)*$/v], holds: ({ scope }) => scope.type === 'module' || scope.type === 'global' },
];
const LOCAL = { kind: 'local', ...VALUES };
const PRIMITIVES: ReadonlySet<ESTree.TSType['type']> = new Set(['TSBigIntKeyword', 'TSBooleanKeyword', 'TSNeverKeyword', 'TSNullKeyword', 'TSNumberKeyword', 'TSObjectKeyword', 'TSStringKeyword', 'TSSymbolKeyword', 'TSUndefinedKeyword', 'TSUnknownKeyword', 'TSVoidKeyword']);
const SIMPLE_SCHEMAS = { Schema: ['Array', 'Literal', 'Literals', 'NonEmptyArray', 'NullOr', 'Option', 'UndefinedOr', 'optional', 'optionalKey'] };
const TABLE_RUNNERS = new Set(['each', 'for']);
const TESTS = new Set(['endsWith', 'every', 'has', 'includes', 'some', 'startsWith', 'test']);
const COMPARISONS: ReadonlySet<ESTree.BinaryExpression['operator']> = new Set(['!=', '!==', '<', '<=', '==', '===', '>', '>=', 'in', 'instanceof']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isLoop = Nodes.is('DoWhileStatement', 'ForInStatement', 'ForOfStatement', 'ForStatement', 'WhileStatement');
const isAmbient = (node: ESTree.Node | undefined): node is ESTree.Node & { readonly declare: true } => node !== undefined && 'declare' in node && node.declare;
const isShape = Nodes.is('TSTypeLiteral', 'TSFunctionType', 'TSConstructorType', 'TSUnionType', 'TSIntersectionType', 'TSTupleType', 'TSArrayType', 'TSMappedType', 'TSTemplateLiteralType');
const isBindable = (name: string): boolean => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);
const isShorthand = ({ parent }: ESTree.Node): boolean => Nodes.as(parent?.type === 'AssignmentPattern' ? parent.parent : parent, 'Property')?.shorthand === true;
const isUntyped = (id: ESTree.BindingPattern): boolean => (id.typeAnnotation ?? null) === null;

// --- [NAMES]

const privateCase = ({ key }: ESTree.AccessorProperty | ESTree.MethodDefinition | ESTree.PropertyDefinition) =>
    key.type === 'PrivateIdentifier' && !VALUES.patterns.some((pattern) => pattern.test(key.name)) && { node: key, messageId: 'cased' as const, data: { name: `#${key.name}`, kind: 'private member', casing: VALUES.casing } };

const isShadowed = ({ childScopes }: Scope, name: string): boolean => childScopes.some((child) => child.set.has(name) || isShadowed(child, name));

const canRename = (program: Program, variable: Variable | undefined, name: string): variable is Variable =>
    variable !== undefined &&
    isBindable(name) &&
    !program.binds(variable.scope, name) &&
    !isShadowed(variable.scope, name) &&
    !variable.scope.through.some(({ identifier }) => identifier.name === name) &&
    variable.references.every(({ from }) => !program.binds(from, name)) &&
    variable.scope.variables.every(
        ({ identifiers: [declared] }) =>
            declared === undefined ||
            declared.name === name ||
            declared.range[0] >= (variable.identifiers[0]?.range[0] ?? 0) ||
            ((declared.parent.type !== 'ImportSpecifier' || Nodes.name(declared.parent.imported) !== name) && [declared.parent, declared.parent.parent].every((holder) => holder?.type !== 'Property' || Nodes.key(holder) !== name)),
    );

// --- [ALIASES]

const aliased = (node: ESTree.Node, name: string, alias: string, to?: FixFn) => ({ node, messageId: 'aliased' as const, data: { name, alias }, to });

const replaced = (program: Program, declaration: ESTree.Node, variable: Variable | undefined, declared: Edit, name: string): FixFn | undefined =>
    variable === undefined || program.reads(variable).some(({ parent }) => parent?.type === 'ExportSpecifier') || declaration.parent?.type === 'ExportNamedDeclaration' || program.source.getCommentsInside(declaration).length > 0 ? undefined : () => [declared, ...Edits.rename(program, variable, name)];

const removed = (program: Program, declaration: ESTree.Node, id: ESTree.Node, name: string): FixFn | undefined => replaced(program, declaration, program.variable(id), Edits.remove(program, declaration), name);

const inlined = (program: Program, { id, parent }: ESTree.VariableDeclarator, name: string): FixFn | undefined => (parent.type === 'VariableDeclaration' && parent.declarations.length === 1 ? removed(program, parent, id, name) : undefined);

const rootName = (name: ESTree.TSTypeName): ESTree.IdentifierReference | undefined => {
    const root = name.type === 'TSQualifiedName' ? rootName(name.left) : name;
    return root?.type === 'Identifier' ? root : undefined;
};

const canRead = (program: Program, root: ESTree.IdentifierReference, variable: Variable | undefined): boolean => {
    const owner = program.variable(root);
    return variable?.defs.length === 1 && variable !== owner && variable.references.every(({ from, init }) => init || program.lookup(from, root.name) === owner);
};

const unparenthesized = (type: ESTree.TSType): ESTree.TSType => (type.type === 'TSParenthesizedType' ? unparenthesized(type.typeAnnotation) : type);

// --- [READERS]

const unread = (program: Program, node: ESTree.Node, kind: 'expression' | 'type' | 'value', isHot = false) => {
    const [variable] = program.source.getDeclaredVariables(node);
    const [read, ...others] = program.reads(variable);
    const isPlaced = (reader: ESTree.Node): boolean => program.references(node).every(({ resolved, identifier }) => (resolved === null ? !program.binds(reader, identifier.name) : resolved.identifiers.some((declared) => Nodes.contains(node, declared)) || program.lookup(reader, identifier.name) === resolved));
    const isEligible = variable?.defs.length === 1 && read !== undefined && others.length === 0 && !Nodes.contains(node, read) && !Exports.of(program).has(node) && !Exports.of(program).values.has(read);
    const isQueried = isEligible && kind === 'value' && Nodes.closest(read, Nodes.is('TSTypeQuery')) !== undefined;
    const isHeld =
        isEligible &&
        ((kind === 'type' && !(Nodes.owner(read, 'TSTypeReference', 'typeName') !== undefined && isPlaced(read))) ||
            (kind === 'value' && Nodes.enclosing(read, (call) => TABLE_RUNNERS.has(Nodes.key(call.callee) ?? '') && call.arguments.some((argument) => Nodes.contains(argument, read))) !== undefined) ||
            (isHot && (isQueried || Nodes.closest(read, Nodes.isCallable) !== undefined || Nodes.closest(read, isLoop) !== undefined)));
    const isText = node.type === 'VariableDeclarator' && isUntyped(node.id) && (node.init?.type === 'Literal' || (node.init?.type === 'TemplateLiteral' && node.init.expressions.length === 0));
    return isEligible && !isHeld && { node: variable.identifiers[0] ?? node, messageId: 'singleUse' as const, data: { name: variable.name, kind }, to: kind === 'value' && !isQueried && isText ? Edits.inline(program, node, read) : undefined };
};

const isTest = (node: ESTree.Node): boolean =>
    (node.type === 'BinaryExpression' && COMPARISONS.has(node.operator)) ||
    (node.type === 'LogicalExpression' && [node.left, node.right].some(isTest)) ||
    (node.type === 'UnaryExpression' && node.operator === '!') ||
    (node.type === 'CallExpression' && node.callee.type === 'MemberExpression' && TESTS.has(Nodes.key(node.callee) ?? ''));

const expression = (program: Program, node: ESTree.Node, held: Site) => {
    const body = Nodes.isCallable(held) && !held.generator ? Nodes.returned(held) : undefined;
    const isPredicate = Nodes.is('TSBooleanKeyword', 'TSTypePredicate')(Nodes.isCallable(held) ? held.returnType?.typeAnnotation : undefined);
    return body !== undefined && !isPredicate && !isTest(body) && !program.has(body, Nodes.is('ArrowFunctionExpression', 'ConditionalExpression', 'FunctionExpression')) && unread(program, node, 'expression');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const declarations = defineRules(import.meta.url, {
    'binding-case': {
        type: 'suggestion',
        description: 'Report a declared name off the casing its kind takes: PascalCase types, camelCase or PascalCase values, and UPPER_SNAKE_CASE module constants',
        messages: { cased: { fix: '`{{name}}` names a {{kind}}, write it in {{casing}}' } },
        check: {
            Program: (_, program) =>
                program.source.scopeManager.scopes.flatMap(({ variables }) =>
                    variables.map((variable) => {
                        const {
                            name,
                            defs: [definition],
                            identifiers: [node],
                        } = variable;
                        const bare = name.replaceAll(/^_+|(?<!_)_+$/gv, '');
                        const { kind, casing, patterns } = KINDS.find(({ holds }) => holds(variable)) ?? LOCAL;
                        const isGiven = definition === undefined || definition.type === 'ImportBinding' || isAmbient(definition.node) || Nodes.closest(definition.node, isAmbient) !== undefined || bare === '' || name.includes('$') || [...variable.identifiers, ...program.reads(variable)].some(isShorthand);
                        const words = bare.split('_').filter((word) => word !== '');
                        const target = name.replace(
                            bare,
                            words
                                .map((word) => (word === word.toUpperCase() ? word.toLowerCase() : word))
                                .map((word, position) => (position === 0 && kind !== 'type' ? word : `${word.charAt(0).toUpperCase()}${word.slice(1)}`))
                                .join(''),
                        );
                        const isPrivate = () => !Exports.of(program).has(definition?.node) && program.reads(variable).every(({ parent }) => parent?.type !== 'ExportSpecifier') && canRename(program, variable, target);
                        return (
                            node !== undefined &&
                            !isGiven &&
                            !patterns.some((pattern) => pattern.test(bare)) && { node, messageId: 'cased', data: { name, kind, casing }, to: isPrivate() ? (): Edit[] => [{ range: [node.range[0], node.range[0] + name.length], text: target }, ...Edits.rename(program, variable, target)] : undefined }
                        );
                    }),
                ),
            AccessorProperty: privateCase,
            MethodDefinition: privateCase,
            PropertyDefinition: privateCase,
        },
    },
    'no-aliased-binding': {
        type: 'suggestion',
        description: 'Report a second name bound to an import, export, destructured key, type, or constant',
        messages: { aliased: { fix: '`{{alias}}` is a second name for `{{name}}`, use `{{name}}` itself' }, collision: 'Rename the local declaration of `{{name}}` and import `{{name}}` without `{{alias}}`' },
        check: {
            ImportSpecifier: (node, program) => {
                const name = Nodes.name(node.imported);
                const alias = node.local.name;
                const variable = name !== alias && isBindable(name) ? program.variable(node.local) : undefined;
                const { type, node: holder } = program.definition(variable?.scope.set.get(name)) ?? {};
                const declaration = Nodes.as(holder?.parent, 'VariableDeclaration') ?? holder;
                const isLocal = type !== undefined && type !== 'ImportBinding' && !isAmbient(declaration) && declaration?.parent?.type !== 'ExportNamedDeclaration' && !Exports.of(program).has(holder);
                return [isLocal && { node, messageId: 'collision', data: { name, alias } }, !isLocal && canRename(program, variable, name) && aliased(node, name, alias, replaced(program, node, variable, { range: [node.imported.range[0], node.range[1]], text: name }, name))];
            },
            TSImportEqualsDeclaration: (node, program) => {
                const { id, moduleReference } = node;
                const target = moduleReference.type === 'TSExternalModuleReference' ? undefined : rootName(moduleReference);
                const name = program.text(moduleReference);
                return target !== undefined && canRead(program, target, program.variable(id)) && aliased(node, name, id.name, removed(program, node, id, name));
            },
            TSTypeAliasDeclaration: (node, program) => {
                const { id, typeAnnotation, typeParameters } = node;
                const type = unparenthesized(typeAnnotation);
                const reference = Nodes.as(type, 'TSTypeReference', 'TSImportType');
                const target = reference?.type === 'TSTypeReference' ? rootName(reference.typeName) : undefined;
                const parameters = typeParameters?.params ?? [];
                const isNamed = target !== undefined || PRIMITIVES.has(type.type) || (reference?.type === 'TSImportType' && reference.qualifier !== null);
                const passes = parameters.map((parameter) => program.text(parameter)).join() === (reference?.typeArguments?.params ?? []).map((argument) => program.text(unparenthesized(argument))).join() && parameters.every(({ name }) => name.name !== target?.name);
                const variable = isNamed && passes ? program.lookup(node, id.name) : undefined;
                const name = program.text(type);
                return variable !== undefined && (target === undefined ? variable.defs.length === 1 : canRead(program, target, variable)) && aliased(node, name, id.name, typeParameters === null ? replaced(program, node, variable, Edits.remove(program, node), name) : undefined);
            },
            ExportSpecifier: (node, program) => {
                const name = Nodes.name(node.local);
                const alias = Nodes.name(node.exported);
                const isReexport = node.parent.type === 'ExportNamedDeclaration' && (node.parent.source !== null || program.definition(node.local)?.type === 'ImportBinding');
                return name !== alias && isBindable(alias) && !isReexport && aliased(node, name, alias);
            },
            'ObjectPattern > Property[shorthand=false]': (node: ESTree.BindingProperty & { readonly parent: ESTree.ObjectPattern }, program) => {
                const name = Nodes.key(node) ?? '';
                const given = Nodes.as(node.value, 'AssignmentPattern');
                const local = Nodes.as(given?.left ?? node.value, 'Identifier');
                const variable = local !== undefined && local.name !== name && (!CAMEL.test(local.name) || CAMEL.test(name)) ? program.variable(local) : undefined;
                const isOmitted = variable?.references.every((reference) => !reference.isRead()) === true && node.parent.properties.at(-1)?.type === 'RestElement';
                const text = given === undefined ? name : `${name} = ${program.text(given.right)}`;
                return local !== undefined && !isOmitted && canRename(program, variable, name) && aliased(node, name, local.name, replaced(program, node, variable, { range: node.range, text }, name));
            },
            'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="Identifier"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.IdentifierReference }, program) => {
                const {
                    id,
                    init,
                    init: { name },
                } = node;
                const variable = program.variable(init);
                const { type, node: owner } = program.definition(variable) ?? {};
                const isStable = type !== undefined && (type !== 'ImportBinding' || owner?.type === 'ImportNamespaceSpecifier') && program.isFixed(variable);
                return id.type === 'Identifier' && isUntyped(id) && isStable && program.reads(id).every((reader) => program.lookup(reader, name) === variable) && aliased(node, name, id.name, inlined(program, node, name));
            },
            'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="MemberExpression"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.MemberExpression }, program) => {
                const { id, init } = node;
                const owner = init.object.type === 'MemberExpression' ? init.object.object : init.object;
                const binding = owner.type === 'Identifier' ? program.variable(owner) : undefined;
                const reads = program.reads(id);
                return (
                    id.type === 'Identifier' &&
                    isUntyped(id) &&
                    node.parent.parent?.type !== 'ExportNamedDeclaration' &&
                    /^effect(?:\/|$)/v.test(program.member(init)?.source ?? '') &&
                    binding !== undefined &&
                    reads.length > 0 &&
                    reads.every((read) => program.lookup(read, binding.name) === binding && read.parent?.type !== 'ExportSpecifier' && Nodes.as(read.parent, 'Property')?.shorthand !== true) &&
                    aliased(node, program.text(init), id.name, inlined(program, node, program.text(init)))
                );
            },
        },
    },
    'no-packed-binding': {
        type: 'suggestion',
        description: 'Report a literal built only to unpack its fields at once',
        messages: { packed: { suggest: 'The literal only groups {{count}} separate values. Bind them directly while preserving when each expression runs' }, dropped: 'The literal evaluates {{count}} values and binds {{bound}}. Make the discarded evaluations explicit' },
        check: {
            'VariableDeclarator[id.type=/^(Array|Object)Pattern$/u]': (node: ESTree.VariableDeclarator, program) => {
                const { id, init, parent } = node;
                const literal = init?.type === 'TSAsExpression' && Nodes.isConst(init.typeAnnotation) ? init.expression : init;
                const fields = (Nodes.as(literal, 'ObjectExpression')?.properties ?? []).map((property) => {
                    const held = property.type === 'Property' && property.kind === 'init' && !property.method ? property : undefined;
                    return [Nodes.key(held), held?.value ?? property] as const;
                });
                const values = new Map(fields);
                const items = Nodes.as(literal, 'ArrayExpression')?.elements ?? [];
                const targets = new Map(Nodes.as(id, 'ObjectPattern')?.properties.map((property) => [Nodes.key(property), property.type === 'Property' ? property.value : property]));
                const isTuple = id.type === 'ArrayPattern' && id.elements.length <= items.length && id.elements.every((element) => element === null || element.type === 'Identifier') && items.every((element) => element !== null && element.type !== 'SpreadElement');
                const isRecord = values.size === fields.length && !values.has(undefined) && !values.has('__proto__') && targets.entries().every(([key, target]) => key !== undefined && target.type === 'Identifier' && values.has(key));
                const pairs = [...(isTuple ? items.map((value, position) => [id.elements[position], value] as const) : []), ...(isRecord ? fields.map(([key, value]) => [targets.get(key), value] as const) : [])];
                const bound = pairs.filter(([target]) => target !== null && target !== undefined).length;
                const isStatement = parent.type === 'VariableDeclaration' && parent.kind === 'const' && parent.declarations.length === 1 && (parent.parent.type === 'BlockStatement' || parent.parent.type === 'Program');
                const isLast = program.source.getDeclaredVariables(node).every((binding) => program.reads(binding).every(({ range }) => range[0] >= parent.range[1]));
                const steps = pairs.map(([target, value]) => `const ${target === null || target === undefined ? '' : program.text(target)} = ${program.text(value)};`);
                const canUnpack = isStatement && isLast && (id.type !== 'ObjectPattern' || id.properties.length === bound) && program.source.getCommentsInside(parent).length === 0;
                return bound > 0 && isUntyped(id) && { node, messageId: bound < pairs.length ? 'dropped' : 'packed', data: { bound, count: pairs.length }, to: canUnpack ? (fixer: Fixer) => fixer.replaceText(parent, steps.join('\n')) : undefined };
            },
        },
    },
    'no-single-use-declaration': {
        type: 'suggestion',
        description: 'Report a module value, function, or type read once, whose body belongs at its reader',
        messages: { singleUse: { fix: '`{{name}}` has one reader, write its {{kind}} there' } },
        check: {
            FunctionDeclaration: (node, program) => expression(program, node, node),
            'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator, program) => {
                const value = node.init === null ? undefined : Nodes.unwrap(node.init);
                const isPlain = (value?.type === 'Literal' && !('regex' in value) && typeof value.value !== 'number') || (value?.type === 'TemplateLiteral' && value.expressions.length === 0);
                const isTable = value?.type === 'ArrayExpression' || value?.type === 'ObjectExpression' || (value?.type === 'NewExpression' && program.isGlobal(value.callee, 'Set')) || (value?.type === 'CallExpression' && program.is(value.callee, SIMPLE_SCHEMAS));
                const isValue = node.parent.parent?.type === 'Program' && (isPlain || (isTable && isUntyped(node.id) && node.init?.type !== 'TSSatisfiesExpression'));
                return [expression(program, node, node.init), isValue && unread(program, node, 'value', !isPlain)];
            },
            TSTypeAliasDeclaration: (node, program) => {
                const { typeAnnotation, typeParameters, parent, declare } = node;
                const isWritten =
                    isShape(typeAnnotation) ||
                    (typeAnnotation.type === 'TSTypeReference' && typeAnnotation.typeArguments !== null && typeParameters === null) ||
                    (typeAnnotation.type === 'TSIndexedAccessType' && !Nodes.isLiteral(Nodes.as(typeAnnotation.indexType, 'TSLiteralType')?.literal, 'Type')) ||
                    (typeAnnotation.type === 'TSTypeOperator' && typeAnnotation.operator === 'keyof');
                return !declare && (parent.type === 'Program' || parent.type === 'BlockStatement') && isWritten && (typeParameters === null || !program.has(typeAnnotation, Nodes.is('TSConditionalType'))) && unread(program, node, 'type');
            },
            TSInterfaceDeclaration: (node, program) => !node.declare && (node.parent.type === 'Program' || node.parent.type === 'BlockStatement') && node.extends.length === 0 && !program.has(node.body, Nodes.is('TSThisType')) && unread(program, node, 'type'),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { declarations };
