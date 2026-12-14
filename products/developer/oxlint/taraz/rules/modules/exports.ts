import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DURABLE_OBJECTS = new Set(['ClusterDurableQueue', 'ClusterEntity', 'ClusterSingleton', 'ClusterWorkflow']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const fieldOf = (body: ESTree.ClassBody, name: string, isStatic: boolean) =>
    body.body
        .values()
        .flatMap<ESTree.Node>((member) => (!isStatic && member.type === 'MethodDefinition' && member.kind === 'constructor' ? member.value.params : [member]))
        .find((member) => {
            const parameter = member.type === 'TSParameterProperty' ? member.parameter : undefined;
            const binding = parameter?.type === 'AssignmentPattern' ? parameter.left : parameter;
            return ('static' in member && member.static === isStatic && Nodes.key(member) === name) || (binding?.type === 'Identifier' && binding.name === name);
        });

// --- [COMPOSITION] ---------------------------------------------------------------------

const exports = Rule.family(import.meta.url, {
    'no-forwarded-member': {
        type: 'suggestion',
        description: 'Report an exported member or accessor that forwards a value its owner or importer already holds',
        messages: {
            imported: 'Readers import `{{value}}` from the module declaring it, remove member `{{key}}`',
            namespace: 'Readers import `{{value}}` from its module, remove the namespace copy',
            forwarded: 'Readers take `{{value}}` from its owner, remove member `{{key}}`',
            local: { fix: '`{{value}}` is read by member `{{key}}` alone, declare its value there' },
        },
        check: {
            MethodDefinition: (method, { sourceCode }) => {
                const { value, parent } = method;
                const returned = method.static && method.kind === 'method' && !method.computed && method.override !== true && !value.async && !value.generator && method.decorators.length === 0 && Exports.isPublic(method) ? Nodes.returned(value) : undefined;
                const projection = returned?.type === 'CallExpression' ? returned.callee : returned;
                const factory = projection?.type === 'MemberExpression' && !projection.computed && !projection.optional && projection.object.type === 'CallExpression' ? projection.object : undefined;
                const callee = factory?.callee;
                const owner = parent.type === 'ClassBody' ? parent.parent : undefined;
                const declared = callee?.type === 'MemberExpression' && !callee.computed && !callee.optional ? Scopes.definition(Scopes.resolve(sourceCode, callee.object))?.node : undefined;
                const key = Nodes.key(method);
                const field = Nodes.key(projection);
                const create = Nodes.key(callee);
                const args = factory?.arguments.concat(returned?.type === 'CallExpression' ? returned.arguments : []);
                const forwards =
                    args?.length === value.params.length &&
                    args.every((arg, index) => {
                        const param = value.params[index];
                        return param !== undefined && (param.decorators?.length ?? 0) === 0 && param.type === 'Identifier' && arg.type === 'Identifier' && param.name === arg.name;
                    });
                const own = forwards && owner?.type === 'ClassDeclaration' && declared === owner && Exports.has(sourceCode, owner) ? owner : undefined;
                const entry = own !== undefined && create !== undefined && create !== key ? fieldOf(own.body, create, true) : undefined;
                const createMethod = entry?.type === 'MethodDefinition' && entry.kind === 'method' && !entry.value.async && !entry.value.generator && Exports.isPublic(entry) ? entry.value : undefined;
                const annotation = createMethod?.returnType?.typeAnnotation;
                const result = annotation === undefined ? Nodes.returned(createMethod) : undefined;
                const instance = (annotation?.type === 'TSTypeReference' ? annotation.typeName : undefined) ?? (result?.type === 'NewExpression' ? result.callee : undefined);
                const target = own !== undefined && field !== undefined && instance !== undefined && Scopes.definition(Scopes.resolve(sourceCode, instance))?.node === own ? own : undefined;
                const member = target === undefined || field === undefined ? undefined : fieldOf(target.body, field, false);
                const shape = target?.superTypeArguments?.params[0];
                const property = result?.type === 'ObjectExpression' && field !== undefined ? Scopes.property(sourceCode, result, field) : undefined;
                const available =
                    (member !== undefined && Exports.isPublic(member)) ||
                    (shape?.type === 'TSTypeLiteral' && Members.is(sourceCode, target?.superClass, { Data: ['Class'] }) && shape.members.some((part) => part.type === 'TSPropertySignature' && !part.computed && part.key.type === 'Identifier' && part.key.name === field)) ||
                    (property !== undefined && property !== null);
                const unique = available && own !== undefined && !own.body.body.some((other) => 'static' in other && other.static && other !== method && Nodes.key(other) === key);
                return unique && returned !== undefined && field !== undefined && key !== undefined ? [{ node: method, messageId: 'forwarded', data: { key, value: sourceCode.getText(returned) } }] : [];
            },
            Program: (_, { sourceCode }) =>
                Exports.members(sourceCode).flatMap(({ key, node, value, accessor }) => {
                    const held = Nodes.unwrap(value);
                    const projection = held.type === 'MemberExpression' && !held.optional ? held : undefined;
                    const receiver = projection?.object ?? held;
                    const variable = Scopes.resolve(sourceCode, receiver);
                    const definition = Scopes.definition(variable);
                    const isOwned = variable !== undefined && definition !== undefined && Scopes.isModuleLevel(variable);
                    const isImported = isOwned && definition.type === 'ImportBinding';
                    const projected = Nodes.key(projection);
                    const owner = definition?.node;
                    const declared = owner?.type === 'VariableDeclarator' && owner.init !== null ? Nodes.unwrap(owner.init) : owner;
                    const isExportedOwner =
                        isOwned &&
                        projected !== undefined &&
                        !Nodes.contains(definition.node, node) &&
                        Exports.list(sourceCode).some((entry) => !entry.typeOnly && entry.declared === definition.node) &&
                        (!Nodes.isClass(declared) || !declared.body.body.some((member) => 'static' in member && member.static && Nodes.key(member) === projected && !Exports.isPublic(member)));
                    const [first, another] = Scopes.reads(variable);
                    const declarator =
                        isOwned &&
                        value.type === 'Identifier' &&
                        definition.node.type === 'VariableDeclarator' &&
                        definition.node.parent.type === 'VariableDeclaration' &&
                        definition.node.parent.kind === 'const' &&
                        definition.node.id.type === 'Identifier' &&
                        (definition.node.id.typeAnnotation ?? null) === null &&
                        first === value &&
                        another === undefined &&
                        !Exports.has(sourceCode, definition.node)
                            ? definition.node
                            : undefined;
                    const init = declarator?.init ?? undefined;
                    const sharesScope = declarator !== undefined && sourceCode.getScope(value) === sourceCode.getScope(declarator);
                    const isCallable = init !== undefined && Nodes.isCallable(Nodes.unwrap(init));
                    const sameName = value.type === 'Identifier' && value.name === key;
                    const next = declarator !== undefined && node.type === 'Property' && !node.computed && node.parent.type === 'ObjectExpression' ? Nodes.closest(node, Nodes.is('VariableDeclarator')) : undefined;
                    const object = next?.init?.type === 'TSAsExpression' && next.init.typeAnnotation.type === 'TSTypeReference' && next.init.typeAnnotation.typeName.type === 'Identifier' && next.init.typeAnnotation.typeName.name === 'const' ? next.init.expression : next?.init;
                    const declaration = declarator?.parent;
                    const statement = next?.parent;
                    const isFirstInitializer =
                        object?.type === 'ObjectExpression' &&
                        object.properties[0] === node &&
                        statement?.type === 'VariableDeclaration' &&
                        statement.declarations[0] === next &&
                        declaration?.type === 'VariableDeclaration' &&
                        declaration.declarations.at(-1) === declarator &&
                        sourceCode.getTokenAfter(declaration)?.range[0] === (statement.parent.type === 'ExportNamedDeclaration' ? statement.parent : statement).range[0];
                    const canInline = declarator !== undefined && sharesScope && object === node.parent && (next?.id.typeAnnotation ?? null) === null && node.type === 'Property' && (!node.shorthand || key !== '__proto__') && (isCallable ? sameName : isFirstInitializer);
                    const receiverName = receiver.type === 'MemberExpression' && receiver.object.type === 'ThisExpression' && !receiver.optional ? Nodes.key(receiver) : undefined;
                    const field = accessor === true && node.type === 'Property' && node.parent.type === 'ObjectExpression' && receiverName !== undefined ? Scopes.property(sourceCode, node.parent, receiverName) : undefined;
                    const classField = node.type === 'MethodDefinition' && node.parent.type === 'ClassBody' && receiverName !== undefined ? fieldOf(node.parent, receiverName, node.static) : undefined;
                    const hasPublicReceiver = classField !== undefined && Exports.isPublic(classField);
                    const ownsSetter =
                        (node.type === 'MethodDefinition' && node.parent.type === 'ClassBody' && node.parent.body.some((element) => element.type === 'MethodDefinition' && element.kind === 'set' && element.static === node.static && Nodes.key(element) === key)) ||
                        (accessor === true && node.type === 'Property' && node.parent.type === 'ObjectExpression' && node.parent.properties.some((property) => property.type === 'Property' && property.kind === 'set' && Nodes.key(property) === key));
                    const namespace = definition?.node.type === 'ImportNamespaceSpecifier';
                    const isProjection = projected !== undefined && !ownsSetter && ((isImported && (namespace || key === projected)) || isExportedOwner || hasPublicReceiver || (field !== undefined && field !== null));
                    const isNamespace = key === undefined || (held.type === 'Identifier' && namespace);
                    const messageId = (isNamespace ? 'namespace' : undefined) ?? (isProjection ? 'forwarded' : undefined) ?? (held.type === 'Identifier' && isImported ? 'imported' : undefined) ?? (canInline || (node.type === 'PropertyDefinition' && node.static && isCallable && sameName) ? 'local' : undefined);
                    return messageId === undefined ? [] : [{ node, messageId, data: { key: key ?? '', value: sourceCode.getText(value) }, to: canInline ? Edits.inline(sourceCode, declarator, value) : undefined }];
                }),
        },
    },
    'no-reexport': {
        type: 'suggestion',
        description: 'Report a second path to a name declared in another module',
        messages: { reexport: 'Readers import from the module declaring the name, remove the second path to it' },
        check: {
            ExportAllDeclaration: (node) => [{ node, messageId: 'reexport' }],
            Program: ({ body }, { sourceCode }) => {
                const forwarded = body.filter((node) => node.type === 'ExportNamedDeclaration').filter((node) => node.source !== null || node.specifiers.some(({ local }) => Scopes.definition(Scopes.resolve(sourceCode, local))?.type === 'ImportBinding'));
                const objects = forwarded.find(
                    ({ source, exportKind, specifiers }) =>
                        source?.value === '@effect/platform-cloudflare/CloudflareDurableObjects' &&
                        exportKind === 'value' &&
                        specifiers.length === DURABLE_OBJECTS.size &&
                        specifiers.every(({ local, exported, exportKind: kind }) => kind === 'value' && Exports.name(local) === Exports.name(exported) && DURABLE_OBJECTS.has(Exports.name(local))),
                );
                const handler =
                    objects === undefined
                        ? undefined
                        : forwarded.find(({ source, exportKind, specifiers }) => source !== null && exportKind === 'value' && specifiers.length === 1 && specifiers.every((entry) => entry.exportKind === 'value' && Exports.name(entry.local) === 'default' && Exports.name(entry.exported) === 'default'));
                const worker = handler !== undefined || (objects !== undefined && body.some((node) => node.type === 'ExportDefaultDeclaration'));
                const copied = Exports.list(sourceCode).flatMap(({ node, declared, binding, typeOnly }) => {
                    const bindingNode = binding?.identifiers[0];
                    const init = declared?.type === 'VariableDeclarator' && declared.parent.type === 'VariableDeclaration' && declared.parent.kind === 'const' ? declared.init : undefined;
                    const unpacked = declared?.type === 'VariableDeclarator' && declared.id.type === 'ObjectPattern' && declared.id.properties.some((property) => property.type === 'Property' && property.value === bindingNode && Nodes.key(property) !== undefined);
                    const value = typeOnly ? undefined : Scopes.origin(sourceCode, node.type === 'ExportDefaultDeclaration' ? node.declaration : init);
                    const direct = value?.type === 'MemberExpression' && !value.optional && Nodes.key(value) !== undefined;
                    const receiver = direct ? Scopes.origin(sourceCode, value.object) : value;
                    const imported = receiver === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, receiver));
                    const namespace = imported?.node.type === 'ImportNamespaceSpecifier';
                    const copiedName = imported?.type === 'ImportBinding' && (node.type === 'ExportDefaultDeclaration' ? namespace && !direct : (declared?.type === 'VariableDeclarator' && declared.id.type === 'Identifier' && !direct) || (namespace && (direct || unpacked)));
                    return copiedName ? [node] : [];
                });
                return [...forwarded.filter((node) => !worker || (node !== objects && node !== handler)), ...copied].map((node) => ({ node, messageId: 'reexport' }));
            },
        },
    },
    'single-export': {
        type: 'suggestion',
        description: 'Report public names that belong to separate module concepts',
        messages: { second: '`{{name}}` adds a second export beside `{{first}}`. Keep the implementation private and let the owner provide its behavior' },
        check: {
            Program: (_, { sourceCode }) => {
                const exports = Exports.list(sourceCode);
                const groups = Map.groupBy(exports.length < 2 ? [] : exports, ({ name }) => name);
                const owned = Array.from(groups.values(), (group) => group.find(({ typeOnly }) => !typeOnly) ?? group[0]).filter((entry) => entry !== undefined);
                const related = new Map<(typeof owned)[number], ReadonlySet<ESTree.Node>>();
                const contract = (entry: (typeof owned)[number]) =>
                    related.getOrInsertComputed(entry, ({ name }) => {
                        const reached = new Set<ESTree.Node>();
                        const visit = (node: ESTree.Node): void => {
                            reached.add(node);
                            const initializer = node.type === 'VariableDeclarator' ? node.init : node;
                            const hidden = Nodes.isCallable(initializer) && (initializer.returnType ?? null) !== null ? initializer.body : null;
                            Iterator.from(Scopes.references(sourceCode, node))
                                .filter(({ identifier }) => hidden === null || !Nodes.contains(hidden, identifier))
                                .flatMap(({ resolved }) => (resolved !== null && Scopes.isModuleLevel(resolved) ? resolved.defs : []))
                                .map(({ node: next }) => next)
                                .filter((next) => !reached.has(next))
                                .forEach(visit);
                        };
                        Iterator.from(groups.get(name) ?? [])
                            .flatMap(({ declared, binding }) => binding?.defs.map(({ node }) => node) ?? (declared === undefined ? [] : [declared]))
                            .filter((node) => !reached.has(node))
                            .forEach(visit);
                        return reached;
                    });
                const primary = owned.find(({ typeOnly }) => !typeOnly) ?? owned.find((entry) => owned.every(({ declared }) => declared !== undefined && contract(entry).has(declared))) ?? owned[0];
                return primary === undefined
                    ? []
                    : owned.flatMap(({ name, node, typeOnly, declared, binding }) => {
                          const companion = typeOnly && ((binding !== undefined && binding === primary.binding) || (declared !== undefined && contract(primary).has(declared)));
                          return name === primary.name || companion ? [] : [{ node, messageId: 'second' as const, data: { name, first: primary.name } }];
                      });
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { exports };
