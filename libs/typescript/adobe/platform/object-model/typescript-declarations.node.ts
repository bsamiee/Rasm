import { readdirSync, readFileSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { getTouchingPropertyName, isParameterDeclaration, isPropertyAccessExpression, isSetAccessorDeclaration, isTypeAliasDeclaration } from '@typescript/native/ast';
import { createFileSystemLayer, createFileSystemWithLib, type FileSystemCallbacks, serverFS } from '@typescript/native/fs';
import { API, type Checker, type Diagnostic, DiagnosticCategory, ModuleKind, ModuleResolutionKind, type Program, type ProjectId, type Signature, type Snapshot, SymbolFlags, type Symbol as TypeScriptSymbol, type Type, TypeFlags, TypeFormatFlags } from '@typescript/native/sync';
import { Array, Effect, Equal, Filter, Function, flow, Option, Predicate, Record, Result, Schema, String, Struct, Tuple } from 'effect';
import { Declaration } from '#/declaration';

// --- [TYPES] ---------------------------------------------------------------------------

interface Source {
    readonly root: string;
    readonly lib: readonly string[];
    readonly types?: readonly string[];
    readonly preamble?: string;
    readonly enumeration?: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT = '/script.ts';

// --- [MODELS] --------------------------------------------------------------------------

const Range = Schema.TemplateLiteralParser([Schema.String, '(Range: ', Schema.Finite, ' to ', Schema.Finite, ')', Schema.String]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const statPath = (path: string) => statSync(path, { throwIfNoEntry: false });
const HOST: FileSystemCallbacks = {
    directoryExists: (path) => statPath(path)?.isDirectory() ?? serverFS.useOS,
    fileExists: (path) => statPath(path)?.isFile() ?? serverFS.useOS,
    getAccessibleEntries: (path) => {
        if (statPath(path)?.isDirectory() !== true) {
            return serverFS.useOS;
        }
        const entries = Array.filterMap(readdirSync(path, { withFileTypes: true }), (entry) => {
            const target = entry.isSymbolicLink() ? statPath(join(path, entry.name)) : entry;
            return target?.isFile() === true || target?.isDirectory() === true ? Result.succeed({ name: entry.name, directory: target.isDirectory(), link: entry.isSymbolicLink() }) : Result.failVoid;
        });
        const [directories, files] = Array.partition(entries, ({ name, directory }) => (directory ? Result.succeed(name) : Result.fail(name)));
        return { files, directories, symlinks: Array.filterMap(entries, ({ name, link }) => (link ? Result.succeed(name) : Result.failVoid)) };
    },
    readFile: (path) => (statPath(path)?.isFile() === true ? readFileSync(path, 'utf-8') : serverFS.useOS),
    realpath: serverFS.identity,
    stat: serverFS.fakeStat,
    writeFile: serverFS.error,
    removeFile: serverFS.error,
};
const formatScript = (preamble: string, program: string) => `${preamble}\n${program}\nexport {};\n`;
const hasFlag = (symbol: TypeScriptSymbol, flags: SymbolFlags) => (symbol.flags & flags) !== 0;
const isFieldEntry = Filter.fromPredicate(([symbol]: readonly [TypeScriptSymbol, Type]) => !hasFlag(symbol, SymbolFlags.Method));
const formatType = (checker: Checker, type: Type) => checker.typeToString(type, undefined, TypeFormatFlags.NoTruncation);
const isPromise = (checker: Checker, type: Type) => (checker.getAwaitedType(type)?.id ?? type.id) !== type.id;
const readBounds = (description: Option.Option<string>) => {
    const range = Option.flatMap(description, Schema.decodeUnknownOption(Range));
    return { minimum: Option.map(range, (parsed) => parsed[2]), maximum: Option.map(range, (parsed) => parsed[4]) };
};
const readDescription = (checker: Checker, symbol: TypeScriptSymbol) => Option.liftPredicate(symbol.getDocumentationComment(checker), String.isNonEmpty);
const readTags = (checker: Checker, symbol: TypeScriptSymbol) => ({
    name: symbol.name,
    description: readDescription(checker, symbol),
    version: Array.findFirst(symbol.getJsDocTags(checker), ({ name }) => name === 'minVersion' || name === 'since').pipe(Option.flatMapNullishOr(Struct.get('text'))),
});
const method = (checker: Checker, tags: ReturnType<typeof readTags>, statics: boolean) => (signature: Signature) => {
    const returns = signature.getReturnType();
    const params = signature.getParameters();
    return Declaration.Method.make({
        ...tags,
        type: Option.some(formatType(checker, returns)),
        static: statics,
        async: isPromise(checker, returns),
        parameters: Array.isReadonlyArrayNonEmpty(params)
            ? Array.zipWith(params, checker.getTypeOfSymbol(params), (parameter, type) => {
                  const description = readDescription(checker, parameter);
                  const node = parameter.valueDeclaration?.resolve();
                  return Declaration.Parameter.make({
                      name: parameter.name,
                      description,
                      ...readBounds(description),
                      type: Option.some(formatType(checker, type)),
                      optional: node !== undefined && isParameterDeclaration(node) && (node.questionToken ?? node.initializer ?? node.dotDotDotToken) !== undefined,
                  });
              })
            : [],
    });
};
const members = (checker: Checker, type: Type, statics: boolean) => {
    const properties = statics ? Array.filter(type.getProperties(), (symbol) => !hasFlag(symbol, SymbolFlags.Prototype)) : type.getProperties();
    const typed = Array.isReadonlyArrayNonEmpty(properties) ? Array.zip(properties, checker.getTypeOfSymbol(properties)) : [];
    const [fields, methods] = Array.partition(typed, ([symbol, value]) => {
        const tags = readTags(checker, symbol);
        const signatures = hasFlag(symbol, SymbolFlags.Method) ? value.getCallSignatures() : [];
        return Array.isReadonlyArrayNonEmpty(signatures)
            ? Result.fail(Array.map(signatures, method(checker, tags, statics)))
            : Result.succeed(Declaration.Field.make({ ...tags, ...readBounds(tags.description), type: Option.some(formatType(checker, value)), static: statics, async: isPromise(checker, value), readonly: checker.isReadonlySymbol(symbol), optional: hasFlag(symbol, SymbolFlags.Optional) }));
    });
    return { fields, methods: Array.flatten(methods) };
};
const listExports = (checker: Checker, symbol: TypeScriptSymbol): readonly TypeScriptSymbol[] =>
    Array.flatMap(checker.getExportsOfModule(symbol), (each) => [each, ...(hasFlag(each, SymbolFlags.Module) && !hasFlag(each, SymbolFlags.Variable | SymbolFlags.Class | SymbolFlags.Function | SymbolFlags.Enum) ? listExports(checker, each) : [])]);
const listEnumerators = (checker: Checker, symbol: TypeScriptSymbol, baseNames: ReadonlySet<string>) => (hasFlag(symbol, SymbolFlags.Namespace) ? checker.getExportsOfModule(symbol) : Array.filter(checker.getTypeOfSymbol(symbol).getProperties(), ({ name }) => !baseNames.has(name)));
const readEnumeration = (checker: Checker, symbol: TypeScriptSymbol, baseNames: ReadonlySet<string>) =>
    Declaration.cases.Enumeration.make({
        ...readTags(checker, symbol),
        members: Array.map(listEnumerators(checker, symbol, baseNames), (each) => {
            const node = each.valueDeclaration?.resolve();
            return { name: each.name, description: readDescription(checker, each), value: Option.fromUndefinedOr(node === undefined ? undefined : checker.getConstantValue(node)) };
        }),
    });
const readClass = (checker: Checker, symbol: TypeScriptSymbol) => {
    const declaredType = checker.getDeclaredTypeOfSymbol(symbol);
    const constructor = hasFlag(symbol, SymbolFlags.Class) ? Option.some(checker.getTypeOfSymbol(symbol)) : Option.none();
    const own = members(checker, declaredType, false);
    const statics = Option.match(constructor, { onNone: () => ({ fields: [], methods: [] }), onSome: (type) => members(checker, type, true) });
    return Declaration.cases.Class.make({
        ...readTags(checker, symbol),
        parents: Array.map(declaredType.getBaseTypes() ?? [], (parent) => formatType(checker, parent)),
        constructible: Option.exists(constructor, (type) => Array.isReadonlyArrayNonEmpty(type.getConstructSignatures())),
        fields: [...own.fields, ...statics.fields],
        methods: [...own.methods, ...statics.methods],
    });
};
const listDeclarations = (checker: Checker, files: readonly string[], base: Option.Option<string>) => () => {
    const symbols = Array.isReadonlyArrayNonEmpty(files) ? Array.filter(checker.getSymbolOfSourceFile(files), Predicate.isNotUndefined) : [];
    const table = Record.fromIterableBy(
        Array.flatMap(symbols, (symbol) => listExports(checker, symbol)),
        Struct.get('name'),
    );
    const enumeration = Option.flatMap(base, (name) => Record.get(table, name)).pipe(Option.map((symbol) => checker.getTypeOfSymbol(symbol)));
    const isEnumeration = (symbol: TypeScriptSymbol) => hasFlag(symbol, SymbolFlags.Enum) || (hasFlag(symbol, SymbolFlags.Variable) && Option.exists(enumeration, (type) => checker.isTypeAssignableTo(checker.getTypeOfSymbol(symbol), type)));
    const [enumerations, others] = Record.partition(table, Filter.fromPredicate(isEnumeration));
    const isEnumerationParent = (parent: Type) => Record.has(enumerations, parent.getSymbol()?.name ?? '');
    const classes = Record.filter(others, (symbol) => {
        if (!hasFlag(symbol, SymbolFlags.Class | SymbolFlags.Interface | SymbolFlags.TypeAlias)) {
            return false;
        }
        const declared = checker.getDeclaredTypeOfSymbol(symbol);
        return Array.isReadonlyArrayNonEmpty(declared.getProperties()) && !(declared.getBaseTypes() ?? []).some(isEnumerationParent);
    });
    const baseNames = new Set(Option.match(enumeration, { onNone: Array.empty<string>, onSome: (type) => Array.map(type.getProperties(), Struct.get('name')) }));
    return { baseNames, classes, enumerations };
};
const buildCatalog =
    (checker: Checker) =>
    ({ baseNames, classes, enumerations }: ReturnType<ReturnType<typeof listDeclarations>>) =>
        Declaration.catalog(
            Record.map(classes, (symbol) => () => readClass(checker, symbol)),
            Record.map(enumerations, (symbol) => () => readEnumeration(checker, symbol, baseNames)),
        );
const readModel =
    (checker: Checker) =>
    ({ baseNames, classes, enumerations }: ReturnType<ReturnType<typeof listDeclarations>>) => {
        const findOwner = (type: Type) =>
            Array.findFirst([type, ...(type.getBaseTypes() ?? [])], (each) => {
                const name = each.getSymbol()?.name;
                return name !== undefined && (Record.has(classes, name) || Record.has(enumerations, name)) ? Option.some(name) : Option.none();
            });
        const listClasses = (types: readonly Type[]) => {
            const constituents = types.flatMap((type) => (type.isUnionType() ? type.getTypes() : [type]));
            return constituents.some(({ flags }) => (flags & TypeFlags.StringLike) !== 0) ? [] : Array.dedupe(Array.filterMap(constituents, flow(findOwner, Result.fromOption(Function.constVoid))));
        };
        const field = ([symbol, read]: readonly [TypeScriptSymbol, Type]) => {
            const owner = read.getSymbol();
            const setter = Array.findFirst(symbol.declarations, (handle) => {
                const node = handle.resolve();
                return node !== undefined && isSetAccessorDeclaration(node) ? Option.fromUndefinedOr(node.parameters[0]?.type) : Option.none();
            });
            return {
                settable: !checker.isReadonlySymbol(symbol),
                collection: owner === undefined ? Option.none() : Array.findFirst(owner.getJsDocTags(checker), ({ name }) => name === 'collection').pipe(Option.flatMapNullishOr(Struct.get('text'))),
                array: read.isTypeReference() && checker.isArrayType(read) ? Option.flatMap(Array.head(checker.getTypeArguments(read)), findOwner) : Option.none(),
                classes: Option.match(setter, { onNone: Array.empty<string>, onSome: (node) => listClasses([checker.getTypeFromTypeNode(node)]) }),
            };
        };
        const parameters = ([, type]: readonly [TypeScriptSymbol, Type]) => {
            const overloads = type.getCallSignatures().map((signature) => {
                const params = signature.getParameters();
                return Array.isReadonlyArrayNonEmpty(params) ? checker.getTypeOfSymbol(params) : [];
            });
            return Array.unfold(0, (index) => {
                const types = Array.getSomes(overloads.map(Array.get(index)));
                return Array.isReadonlyArrayNonEmpty(types) ? Option.some([listClasses(types), index + 1] as const) : Option.none();
            });
        };
        return {
            classes: Record.map(classes, (symbol) => {
                const properties = checker.getDeclaredTypeOfSymbol(symbol).getProperties();
                const [fields, methods] = Array.partition(Array.zip(properties, checker.getTypeOfSymbol(properties)), isFieldEntry);
                return {
                    fields: Record.map(Record.fromIterableBy(fields, flow(Tuple.get(0), Struct.get('name'))), field),
                    methods: Record.map(Record.fromIterableBy(methods, flow(Tuple.get(0), Struct.get('name'))), parameters),
                };
            }),
            enumerations: Record.map(enumerations, (symbol) => Array.map(listEnumerators(checker, symbol, baseNames), Struct.get('name'))),
        };
    };
const toFinding = (program: Program, checker: Checker, lines: number) => (diagnostic: Diagnostic) => ({
    line: Option.map(Option.fromUndefinedOr(diagnostic.startPosition), ({ line }) => line - lines + 1),
    code: diagnostic.code,
    text: diagnostic.text,
    declared: Option.fromUndefinedOr(program.getSourceFile(SCRIPT)).pipe(
        Option.flatMap((source) => Option.liftPredicate(getTouchingPropertyName(source, diagnostic.pos).parent, isPropertyAccessExpression)),
        Option.flatMapNullishOr(({ expression }) => {
            const type = checker.getTypeAtLocation(expression);
            return type.getAliasSymbol() ?? type.getSymbol() ?? checker.getSymbolAtLocation(expression);
        }),
        Option.flatMap((symbol) => {
            if (!hasFlag(symbol, SymbolFlags.TypeLiteral)) {
                return Option.some(symbol.name);
            }
            const parent = symbol.declarations[0]?.resolve()?.parent;
            return parent !== undefined && isTypeAliasDeclaration(parent) ? Option.some(parent.name.text) : Option.none();
        }),
    ),
});
const makeChecker = (base: Snapshot, id: ProjectId, preamble: string) => {
    const offset = preamble.split('\n').length;
    return (code: string) =>
        Effect.sync(() => {
            using next = base.update({ fileSystem: createFileSystemLayer([[SCRIPT, formatScript(preamble, code)]]), fileNotifications: { changed: [SCRIPT] }, ensurePrograms: true });
            const project = Option.getOrThrow(Option.fromUndefinedOr(next.getProject(id)));
            return [...project.program.getSyntacticDiagnostics(SCRIPT), ...project.program.getSemanticDiagnostics(SCRIPT)].filter(flow(Struct.get('category'), Equal.equals(DiagnosticCategory.Error))).map(toFinding(project.program, project.checker, offset));
        });
};
const openSource = (api: API, modules: string, libraries: Parameters<typeof createFileSystemWithLib>[1]) =>
    Effect.fnUntraced(function* (source: Source) {
        const preamble = source.preamble ?? '';
        const packageRoot = join(modules, source.root);
        const base = api.createSnapshot({
            fileSystem: createFileSystemWithLib([[SCRIPT, formatScript(preamble, '')]], libraries),
            createPrograms: [{ rootFiles: [SCRIPT], compilerOptions: { module: ModuleKind.ESNext, moduleResolution: ModuleResolutionKind.Bundler, strict: false, skipLibCheck: true, noEmit: true, lib: [...source.lib], types: [...(source.types ?? [])] } }],
        });
        const [program] = base.operation.createdPrograms;
        const { id, checker } = program.getProject();
        const files = program.getSourceFileNames().filter(String.startsWith(packageRoot));
        const declarations = yield* Effect.cached(Effect.sync(listDeclarations(checker, files, Option.fromUndefinedOr(source.enumeration))));
        const catalog = yield* Effect.cached(Effect.map(declarations, buildCatalog(checker)));
        return {
            check: makeChecker(base, id, preamble),
            catalog,
            model: Effect.map(declarations, readModel(checker)),
        };
    });
const readTypeScript = (modules: string, compiler: Option.Option<{ readonly executable: string; readonly library: string }> = Option.none()) => {
    const mounts = { '/node_modules': { target: modules, host: true } };
    const { libraries, options } = Option.match(compiler, {
        onNone: () => ({ libraries: { symlinks: mounts }, options: { cwd: '/', fs: HOST } }),
        onSome: ({ executable, library }) => ({
            libraries: { defaultLibraryPath: dirname(executable), symlinks: { ...mounts, [dirname(executable)]: { target: library, host: true } } },
            options: { cwd: '/', fs: HOST, tsserverPath: executable },
        }),
    });
    return Effect.acquireDisposable(Effect.sync(() => new API(options))).pipe(Effect.map((opened) => openSource(opened, modules, libraries)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { readTypeScript };
