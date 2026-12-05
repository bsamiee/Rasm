import { readdirSync, readFileSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { getTouchingPropertyName, isParameterDeclaration, isPropertyAccessExpression, isSetAccessorDeclaration, isTypeAliasDeclaration, type SourceFile } from '@typescript/native/ast';
import { createFileSystemLayer, createFileSystemWithLib, type FileSystemCallbacks, serverFS } from '@typescript/native/fs';
import { API, type Checker, DiagnosticCategory, ModuleKind, ModuleResolutionKind, type ProjectId, type Snapshot, SymbolFlags, type Symbol as TypeScriptSymbol, type Type, TypeFlags, TypeFormatFlags } from '@typescript/native/sync';
import { Array, Effect, Filter, Option, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Declaration } from '#/declaration';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT = '/script.ts';

// --- [MODELS] --------------------------------------------------------------------------

const Range = Schema.TemplateLiteralParser([Schema.String, '(Range: ', Schema.Finite, ' to ', Schema.Finite, ')', Schema.String]);

// --- [SERVICES] ------------------------------------------------------------------------

class DeclarationReader {
    readonly #checker: Checker;
    readonly #classes: Record.ReadonlyRecord<string, TypeScriptSymbol>;
    readonly #enumerations: Record.ReadonlyRecord<string, TypeScriptSymbol>;
    readonly #baseNames: ReadonlySet<string>;

    constructor(checker: Checker, files: readonly string[], base: Option.Option<string>) {
        this.#checker = checker;
        const symbols = Array.isReadonlyArrayNonEmpty(files) ? checker.getSymbolOfSourceFile(files).filter(Predicate.isNotUndefined) : [];
        const table = Record.fromIterableBy(
            symbols.values().flatMap((symbol) => this.#exports(symbol)),
            Struct.get('name'),
        );
        const enumeration = Option.flatMap(base, (name) => Record.get(table, name)).pipe(Option.map((symbol) => checker.getTypeOfSymbol(symbol)));
        const [enumerations, others] = Record.partition(
            table,
            Filter.fromPredicate((symbol) => hasFlag(symbol, SymbolFlags.Enum) || (hasFlag(symbol, SymbolFlags.Variable) && Option.exists(enumeration, (type) => checker.isTypeAssignableTo(checker.getTypeOfSymbol(symbol), type)))),
        );
        this.#enumerations = enumerations;
        this.#classes = Record.filter(others, (symbol) => {
            if (!hasFlag(symbol, SymbolFlags.Class | SymbolFlags.Interface | SymbolFlags.TypeAlias)) {
                return false;
            }
            const declared = checker.getDeclaredTypeOfSymbol(symbol);
            return (
                Array.isReadonlyArrayNonEmpty(declared.getProperties()) &&
                (Record.isEmptyReadonlyRecord(enumerations) ||
                    !(declared.getBaseTypes() ?? []).some((parent) => {
                        const name = parent.getSymbol()?.name;
                        return name !== undefined && Record.has(enumerations, name);
                    }))
            );
        });
        this.#baseNames = new Set(Option.match(enumeration, { onNone: () => [], onSome: (type) => type.getProperties().values().map(Struct.get('name')) }));
    }

    catalog() {
        return Declaration.catalog(
            Record.map(this.#classes, (symbol) => () => this.#readClass(symbol)),
            Record.map(this.#enumerations, (symbol) => () => this.#readEnumeration(symbol)),
        );
    }

    model() {
        return {
            classes: Record.map(this.#classes, (symbol) => {
                const properties = this.#checker.getDeclaredTypeOfSymbol(symbol).getProperties();
                const [fields, methods] = Array.partition(Array.zip(properties, this.#checker.getTypeOfSymbol(properties)), ([property, type]) =>
                    hasFlag(property, SymbolFlags.Method) ? Result.fail([property.name, this.#parameters(type)] as const) : Result.succeed([property.name, this.#field(property, type)] as const),
                );
                return { fields: Record.fromEntries(fields), methods: Record.fromEntries(methods) };
            }),
            enumerations: Record.map(this.#enumerations, (symbol) => Array.map(this.#enumerators(symbol), Struct.get('name'))),
        };
    }

    #formatType(type: Type) {
        return this.#checker.typeToString(type, undefined, TypeFormatFlags.NoTruncation);
    }

    #isPromise(type: Type) {
        return (this.#checker.getAwaitedType(type)?.id ?? type.id) !== type.id;
    }

    #description(symbol: TypeScriptSymbol) {
        return Option.liftPredicate(symbol.getDocumentationComment(this.#checker), String.isNonEmpty);
    }

    #tags(symbol: TypeScriptSymbol) {
        return {
            name: symbol.name,
            description: this.#description(symbol),
            version: Array.findFirst(symbol.getJsDocTags(this.#checker), ({ name }) => name === 'minVersion' || name === 'since').pipe(Option.flatMapNullishOr(Struct.get('text'))),
        };
    }

    #exports(symbol: TypeScriptSymbol): readonly TypeScriptSymbol[] {
        return Array.flatMap(this.#checker.getExportsOfModule(symbol), (each) => [each, ...(hasFlag(each, SymbolFlags.Module) && !hasFlag(each, SymbolFlags.Variable | SymbolFlags.Class | SymbolFlags.Function | SymbolFlags.Enum) ? this.#exports(each) : [])]);
    }

    #enumerators(symbol: TypeScriptSymbol) {
        return hasFlag(symbol, SymbolFlags.Namespace)
            ? this.#checker.getExportsOfModule(symbol)
            : this.#checker
                  .getTypeOfSymbol(symbol)
                  .getProperties()
                  .filter(({ name }) => !this.#baseNames.has(name));
    }

    readonly #parameter = (parameter: TypeScriptSymbol, type: Type) => {
        const description = this.#description(parameter);
        const node = parameter.valueDeclaration?.resolve();
        return Declaration.Parameter.make({
            name: parameter.name,
            description,
            ...readBounds(description),
            type: Option.some(this.#formatType(type)),
            optional: node !== undefined && isParameterDeclaration(node) && (node.questionToken ?? node.initializer ?? node.dotDotDotToken) !== undefined,
        });
    };

    #members(type: Type, statics: boolean) {
        const properties = statics ? Array.filter(type.getProperties(), (symbol) => !hasFlag(symbol, SymbolFlags.Prototype)) : type.getProperties();
        const typed = Array.isReadonlyArrayNonEmpty(properties) ? Array.zip(properties, this.#checker.getTypeOfSymbol(properties)) : [];
        const [fields, methods] = Array.partition(typed, ([symbol, value]) => {
            const tags = this.#tags(symbol);
            const signatures = hasFlag(symbol, SymbolFlags.Method) ? value.getCallSignatures() : [];
            if (Array.isReadonlyArrayNonEmpty(signatures)) {
                return Result.fail(
                    Array.map(signatures, (signature) => {
                        const returns = signature.getReturnType();
                        const params = signature.getParameters();
                        return Declaration.Method.make({
                            ...tags,
                            type: Option.some(this.#formatType(returns)),
                            static: statics,
                            async: this.#isPromise(returns),
                            parameters: Array.isReadonlyArrayNonEmpty(params) ? Array.zipWith(params, this.#checker.getTypeOfSymbol(params), this.#parameter) : [],
                        });
                    }),
                );
            }
            return Result.succeed(Declaration.Field.make({ ...tags, ...readBounds(tags.description), type: Option.some(this.#formatType(value)), static: statics, async: this.#isPromise(value), readonly: this.#checker.isReadonlySymbol(symbol), optional: hasFlag(symbol, SymbolFlags.Optional) }));
        });
        return { fields, methods: Array.flatten(methods) };
    }

    #readClass(symbol: TypeScriptSymbol) {
        const declaredType = this.#checker.getDeclaredTypeOfSymbol(symbol);
        const constructor = hasFlag(symbol, SymbolFlags.Class) ? Option.some(this.#checker.getTypeOfSymbol(symbol)) : Option.none();
        const own = this.#members(declaredType, false);
        const statics = Option.match(constructor, { onNone: () => ({ fields: [], methods: [] }), onSome: (type) => this.#members(type, true) });
        return Declaration.cases.Class.make({
            ...this.#tags(symbol),
            parents: Array.map(declaredType.getBaseTypes() ?? [], (parent) => this.#formatType(parent)),
            constructible: Option.exists(constructor, (type) => Array.isReadonlyArrayNonEmpty(type.getConstructSignatures())),
            fields: [...own.fields, ...statics.fields],
            methods: [...own.methods, ...statics.methods],
        });
    }

    #readEnumeration(symbol: TypeScriptSymbol) {
        return Declaration.cases.Enumeration.make({
            ...this.#tags(symbol),
            members: Array.map(this.#enumerators(symbol), (each) => {
                const node = each.valueDeclaration?.resolve();
                return { name: each.name, description: this.#description(each), value: Option.fromUndefinedOr(node === undefined ? undefined : this.#checker.getConstantValue(node)) };
            }),
        });
    }

    #ownerName(type: Type): string | undefined {
        const name = type.getSymbol()?.name;
        return name !== undefined && (Record.has(this.#classes, name) || Record.has(this.#enumerations, name)) ? name : undefined;
    }

    #findOwner(type: Type): string | undefined {
        return (
            this.#ownerName(type) ??
            (type.getBaseTypes() ?? [])
                .values()
                .map((base) => this.#ownerName(base))
                .find(Predicate.isNotUndefined)
        );
    }

    #listClasses(types: Iterable<Type>): readonly string[] {
        const constituents = Iterator.from(types)
            .flatMap((type) => (type.isUnionType() ? type.getTypes() : [type]))
            .toArray();
        return constituents.some(({ flags }) => (flags & TypeFlags.StringLike) !== 0)
            ? []
            : [
                  ...new Set(
                      constituents
                          .values()
                          .map((type) => this.#findOwner(type))
                          .filter(Predicate.isNotUndefined),
                  ),
              ];
    }

    #field(symbol: TypeScriptSymbol, read: Type) {
        const owner = read.getSymbol();
        const setter = Array.findFirst(symbol.declarations, (handle) => {
            const node = handle.resolve();
            return node !== undefined && isSetAccessorDeclaration(node) ? Option.fromUndefinedOr(node.parameters[0]?.type) : Option.none();
        });
        return {
            settable: !this.#checker.isReadonlySymbol(symbol),
            collection: owner === undefined ? Option.none() : Array.findFirst(owner.getJsDocTags(this.#checker), ({ name }) => name === 'collection').pipe(Option.flatMapNullishOr(Struct.get('text'))),
            array: read.isTypeReference() && this.#checker.isArrayType(read) ? Option.flatMapNullishOr(Array.head(this.#checker.getTypeArguments(read)), (argument) => this.#findOwner(argument)) : Option.none(),
            classes: Option.match(setter, { onNone: Array.empty<string>, onSome: (node) => this.#listClasses([this.#checker.getTypeFromTypeNode(node)]) }),
        };
    }

    #parameters(type: Type) {
        const overloads = type.getCallSignatures().map((signature) => {
            const params = signature.getParameters();
            return Array.isReadonlyArrayNonEmpty(params) ? this.#checker.getTypeOfSymbol(params) : [];
        });
        return Iterator.zip(overloads, { mode: 'longest' })
            .map((column) => this.#listClasses(column.values().filter(Predicate.isNotUndefined)))
            .toArray();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const statPath = (path: string) => statSync(path, { throwIfNoEntry: false });
const HOST: FileSystemCallbacks = {
    directoryExists: (path) => statPath(path)?.isDirectory() ?? serverFS.useOS,
    fileExists: (path) => statPath(path)?.isFile() ?? serverFS.useOS,
    getAccessibleEntries: (path) => {
        if (statPath(path)?.isDirectory() !== true) {
            return serverFS.useOS;
        }
        const entries = readdirSync(path, { withFileTypes: true })
            .values()
            .map((entry) => {
                const target = entry.isSymbolicLink() ? statPath(join(path, entry.name)) : entry;
                return target?.isFile() === true || target?.isDirectory() === true ? { name: entry.name, directory: target.isDirectory(), link: entry.isSymbolicLink() } : undefined;
            })
            .filter(Predicate.isNotUndefined)
            .toArray();
        const [directories, files] = Array.partition(entries, ({ name, directory }) => (directory ? Result.succeed(name) : Result.fail(name)));
        return {
            files,
            directories,
            symlinks: entries
                .values()
                .filter(({ link }) => link)
                .map(Struct.get('name'))
                .toArray(),
        };
    },
    readFile: (path) => (statPath(path)?.isFile() === true ? readFileSync(path, 'utf-8') : serverFS.useOS),
    realpath: serverFS.identity,
    stat: serverFS.fakeStat,
    writeFile: serverFS.error,
    removeFile: serverFS.error,
};
const formatScript = (preamble: string, program: string) => `${preamble}\n${program}\nexport {};\n`;
const hasFlag = (symbol: TypeScriptSymbol, flags: SymbolFlags) => (symbol.flags & flags) !== 0;
const readBounds = (description: Option.Option<string>) => {
    const range = Option.flatMap(description, Schema.decodeUnknownOption(Range));
    return { minimum: Option.map(range, (parsed) => parsed[2]), maximum: Option.map(range, (parsed) => parsed[4]) };
};
const declaredAt = (file: Option.Option<SourceFile>, checker: Checker, pos: number) =>
    file.pipe(
        Option.flatMap((source) => Option.liftPredicate(getTouchingPropertyName(source, pos).parent, isPropertyAccessExpression)),
        Option.flatMapNullishOr(({ expression }) => {
            const type = checker.getTypeAtLocation(expression);
            return type.getAliasSymbol() ?? type.getSymbol() ?? checker.getSymbolAtLocation(expression);
        }),
        Option.flatMapNullishOr((symbol) => {
            if (!hasFlag(symbol, SymbolFlags.TypeLiteral)) {
                return symbol.name;
            }
            const parent = symbol.declarations[0]?.resolve()?.parent;
            return parent !== undefined && isTypeAliasDeclaration(parent) ? parent.name.text : undefined;
        }),
    );
const checkScript = (base: Snapshot, id: ProjectId, preamble: string) => {
    const offset = preamble.split('\n').length;
    return (code: string) =>
        Effect.sync(() => {
            using next = base.update({ fileSystem: createFileSystemLayer([[SCRIPT, formatScript(preamble, code)]]), fileNotifications: { changed: [SCRIPT] }, ensurePrograms: true });
            const project = UndefinedOr.getOrThrow(next.getProject(id));
            const file = Option.fromUndefinedOr(project.program.getSourceFile(SCRIPT));
            return Iterator.concat(project.program.getSyntacticDiagnostics(SCRIPT), project.program.getSemanticDiagnostics(SCRIPT))
                .filter(({ category }) => Object.is(category, DiagnosticCategory.Error))
                .map((diagnostic) => ({
                    line: Option.map(Option.fromUndefinedOr(diagnostic.startPosition), ({ line }) => line - offset + 1),
                    code: diagnostic.code,
                    text: diagnostic.text,
                    declared: declaredAt(file, project.checker, diagnostic.pos),
                }))
                .toArray();
        });
};
const readTypeScript = (modules: string, compiler: Option.Option<{ readonly executable: string; readonly library: string }> = Option.none()) => {
    const mounts = { '/node_modules': { target: modules, host: true } };
    const { libraries, options } = Option.match(compiler, {
        onNone: () => ({ libraries: { symlinks: mounts }, options: { cwd: '/', fs: HOST } }),
        onSome: ({ executable, library }) => ({
            libraries: { defaultLibraryPath: dirname(executable), symlinks: { ...mounts, [dirname(executable)]: { target: library, host: true } } },
            options: { cwd: '/', fs: HOST, tsserverPath: executable },
        }),
    });
    return Effect.acquireDisposable(Effect.sync(() => new API(options))).pipe(
        Effect.map((api) =>
            Effect.fnUntraced(function* (source: { readonly root: string; readonly lib: readonly string[]; readonly types?: readonly string[]; readonly preamble?: string; readonly enumeration?: string }) {
                const preamble = source.preamble ?? '';
                const packageRoot = join(modules, source.root);
                const base = api.createSnapshot({
                    fileSystem: createFileSystemWithLib([[SCRIPT, formatScript(preamble, '')]], libraries),
                    createPrograms: [{ rootFiles: [SCRIPT], compilerOptions: { module: ModuleKind.ESNext, moduleResolution: ModuleResolutionKind.Bundler, strict: false, skipLibCheck: true, noEmit: true, lib: [...source.lib], types: [...(source.types ?? [])] } }],
                });
                const [program] = base.operation.createdPrograms;
                const { id, checker } = program.getProject();
                const files = program.getSourceFileNames().filter(String.startsWith(packageRoot));
                const reader = yield* Effect.cached(Effect.sync(() => new DeclarationReader(checker, files, Option.fromUndefinedOr(source.enumeration))));
                const catalog = yield* Effect.cached(Effect.map(reader, (loaded) => loaded.catalog()));
                return {
                    check: checkScript(base, id, preamble),
                    catalog,
                    model: Effect.map(reader, (loaded) => loaded.model()),
                };
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { readTypeScript };
