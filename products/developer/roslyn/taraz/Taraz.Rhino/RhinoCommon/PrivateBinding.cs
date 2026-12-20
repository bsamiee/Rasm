using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class PrivatePointerRule() : CompilationStartAnalyzer(Descriptors.PrivatePointer) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:Rhino.Runtime.Interop") is not { } interop) return [];

        INamedTypeSymbol? accessor = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute");
        INamedTypeSymbol? accessorType = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");
        INamedTypeSymbol? library = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
        INamedTypeSymbol? flags = host.Type(typeof(BindingFlags));
        object? fieldKind = host.Members("F:System.Runtime.CompilerServices.UnsafeAccessorKind.Field").OfType<IFieldSymbol>().SingleOrDefault()?.ConstantValue;
        object? methodKind = host.Members("F:System.Runtime.CompilerServices.UnsafeAccessorKind.Method").OfType<IFieldSymbol>().SingleOrDefault()?.ConstantValue;
        ISymbol? nameOption = accessor?.GetMembers("Name").SingleOrDefault();
        ISymbol? entryOption = library?.GetMembers("EntryPoint").SingleOrDefault();
        ISymbol? selections = host.Members("P:Rhino.RhinoDoc.NamedSelections").SingleOrDefault();
        ILookup<string, (IMethodSymbol Public, INamedTypeSymbol Receiver, bool Options)> pointers = (
            from row in new[] {
                (Name: "ConstPointer", Options: false, Methods: GetMethods(interop, "NativeGeometryConstPointer", "RhinoObjectConstPointer")),
                (Name: "NonConstPointer", Options: false, Methods: GetMethods(interop, "NativeGeometryNonConstPointer", "NativeNonConstPointer", "PlugInPointer")),
                (Name: "ConstPointer", Options: true, Methods: GetMethods(interop, "FileReadOptionsConstPointer", "FileWriteOptionsConstPointer")),
            }
            from method in row.Methods
            where method.Parameters is [{ Type: INamedTypeSymbol }]
            select (row.Name, Public: method, Receiver: (INamedTypeSymbol)method.Parameters[0].Type, row.Options)
        ).ToLookup(static row => row.Name, static row => (row.Public, row.Receiver, row.Options), StringComparer.Ordinal);
        ImmutableDictionary<string, ISymbol> imports = (
            from row in new[] {
                (Entry: "ON_Mesh_Compact", Public: "M:Rhino.Geometry.Mesh.Compact"),
                (Entry: "ON_Brep_Compact", Public: "M:Rhino.Geometry.Brep.Compact"),
                (Entry: "ON_Mesh_Append", Public: "M:Rhino.Geometry.Mesh.Append(Rhino.Geometry.Mesh)"),
                (Entry: "ON_Mesh_Append2", Public: "M:Rhino.Geometry.Mesh.Append(System.Collections.Generic.IEnumerable{Rhino.Geometry.Mesh})"),
                (Entry: "ON_Font_GetAppleFont", Public: "M:Rhino.Runtime.Interop.NSFontFromFont(Rhino.DocObjects.Font)"),
                (Entry: "ON_Font_GetAppleFont2", Public: "M:Rhino.Runtime.Interop.NSFontFromFont(Rhino.DocObjects.Font,System.Double)"),
                (Entry: "CRhinoDoc_GetFromId", Public: "M:Rhino.Runtime.Interop.NativeRhinoDocPointer(Rhino.RhinoDoc)"),
            }
            from member in host.Members(row.Public)
            select (row.Entry, Public: member)
        ).ToImmutableDictionary(static row => row.Entry, static row => row.Public, StringComparer.Ordinal);
        ISymbol? id = host.Members("P:Rhino.PlugIns.PlugIn.Id").SingleOrDefault();
        Lazy<ISymbol?> hiddenId = new(() => id?.ContainingType is { } owner ? WithPrivateMembers(owner)?.GetMembers("m_id").OfType<IFieldSymbol>().FirstOrDefault() : null);
        ImmutableDictionary<ISymbol, SymbolKind> lookups = (
            from row in new[] {
                (Name: nameof(Type.GetField), Kind: SymbolKind.Field), (Name: nameof(Type.GetMethod), Kind: SymbolKind.Method),
            }
            from method in host.Members($"O:{typeof(Type).FullName}.{row.Name}").OfType<IMethodSymbol>()
            where method.Parameters is [{ Type.SpecialType: SpecialType.System_String }, ..]
            select (Member: (ISymbol)method, row.Kind)
        ).ToImmutableDictionary(static row => row.Member, static row => row.Kind, SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> reflectedReads = host.Members(
            $"O:{typeof(FieldInfo).FullName}.{nameof(FieldInfo.GetValue)}", $"O:{typeof(MethodBase).FullName}.{nameof(MethodBase.Invoke)}");
        ImmutableArray<ISymbol> typeLookups = [
            .. host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetType)}").OfType<IMethodSymbol>()
                .Where(static method => method is { IsStatic: true, Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] }),
        ];
        ConcurrentDictionary<IMethodSymbol, (string Name, ISymbol? Public, Func<IInvocationOperation, bool>? When)> accessors = new(SymbolEqualityComparer.Default);

        ISymbol? SelectionTable(string typeName)
            => selections is not null && QualifiedName(typeName) is ("Commands.ViewModels.NamedSelectionsViewModel", var reference, var assembly)
                && string.Equals(assembly.Name, "Commands", StringComparison.OrdinalIgnoreCase)
                && host.Compilation.ReferencedAssemblyNames.All(identity => !AssemblyIdentityComparer.Default.ReferenceMatchesDefinition(reference, identity))
                ? selections
                : null;

        INamedTypeSymbol? WithPrivateMembers(ITypeSymbol type)
            => InAssemblyOf(type, interop) && type.OriginalDefinition.GetDocumentationCommentId() is { } declaration
                ? DocumentationCommentId.GetSymbolsForDeclarationId(declaration, host.AllMetadata).OfType<INamedTypeSymbol>()
                    .FirstOrDefault(candidate => candidate.ContainingAssembly.Identity.Equals(type.ContainingAssembly.Identity))
                : null;

        INamedTypeSymbol? Receiver(IParameterSymbol parameter)
            => FindAttribute(parameter, accessorType) is { ConstructorArguments: [{ Value: string typeName }] }
                ? QualifiedName(typeName) is (var metadataName, var reference, _)
                    ? host.Compilation.GetTypesByMetadataName(metadataName)
                        .FirstOrDefault(type => AssemblyIdentityComparer.Default.ReferenceMatchesDefinition(reference, type.ContainingAssembly.Identity))
                    : null
                : parameter.Type as INamedTypeSymbol;

        (IMethodSymbol Public, Func<IInvocationOperation, bool>? When)? PointerReplacement(INamedTypeSymbol receiver, string name, ImmutableArray<IParameterSymbol> inputs)
            => pointers[name].Where(row => InheritsFrom(receiver, row.Receiver)
                    && (row.Options, inputs) is (false, []) or (true, [{ RefKind: RefKind.None, Type.SpecialType: SpecialType.System_Boolean }]))
                .Take(2).ToImmutableArray() is [var pointer]
                ? (pointer.Public, pointer.Options ? static call => Argument(call, 1)?.ConstantValue is { HasValue: true, Value: true } : null)
                : null;

        (string Name, ISymbol? Public, Func<IInvocationOperation, bool>? When) Target(IMethodSymbol method)
            => method is { IsExtern: true, IsStatic: true, Parameters: [var instance, ..] }
                && FindAttribute(method, accessor) is { ConstructorArguments: [{ Value: { } value }] } attribute
                && (Equals(value, fieldKind) || Equals(value, methodKind))
                && Receiver(instance) is { } receiver && WithPrivateMembers(receiver) is { } declaring
                && (NamedArgument(attribute, nameOption) ?? method.Name) is var name
                && BaseTypesAndSelf(declaring).SelectMany(owner => owner.GetMembers(name)).FirstOrDefault(candidate
                    => candidate.DeclaredAccessibility is not Accessibility.Public && !candidate.IsStatic
                        && IsSameReference(MemberType(candidate), method.ReturnType) && candidate switch {
                            IFieldSymbol => Equals(value, fieldKind) && method.Parameters.Length is 1 && (method.ReturnsByRef || method.ReturnsByRefReadonly),
                            IMethodSymbol hidden => Equals(value, methodKind) && hidden.RefKind == method.RefKind && IsSameSignature(hidden.Parameters, method.Parameters.RemoveAt(0)),
                            _ => false,
                        }) is { } target
                    ? target switch {
                        IFieldSymbol when IsSame(target, hiddenId.Value)
                            => (name, id, static call => !IsWrite(call) && call.Syntax.Parent is not RefExpressionSyntax && ExplicitParent(call) is not IAddressOfOperation),
                        IMethodSymbol { RefKind: RefKind.None, Parameters: var inputs }
                            when PointerReplacement(receiver, name, inputs) is (var publicMethod, var when)
                            => (name, publicMethod, when),
                        _ => (name, null, null),
                    }
                    : (method.Name, null, null);

        ISymbol? ReflectedMember(IInvocationOperation read, IInvocationOperation lookup, INamedTypeSymbol type, string name, SymbolKind kind, DataFlow flow)
            => lookup.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, flags))?.Value is { } options
                && flow.ReachingDefinitions(options) is [{ ConstantValue: { HasValue: true, Value: int bits } }]
                && (BindingFlags)bits is var binding && binding.HasFlag(BindingFlags.NonPublic | BindingFlags.Instance)
                && Argument(read, 0) is { } instance && InheritsFrom(SkipConversions(instance).Type, type) && WithPrivateMembers(type) is { } declaring
                && (binding.HasFlag(BindingFlags.DeclaredOnly) ? [declaring] : BaseTypesAndSelf(declaring))
                    .SelectMany(owner => binding.HasFlag(BindingFlags.IgnoreCase)
                        ? owner.GetMembers().Where(member => string.Equals(member.Name, name, StringComparison.OrdinalIgnoreCase)) : owner.GetMembers(name))
                    .Where(member => member.Kind == kind && !member.IsStatic && (IsSame(member.ContainingType, declaring) || member.DeclaredAccessibility is not Accessibility.Private))
                    .Take(2).ToImmutableArray() is [{ DeclaredAccessibility: not Accessibility.Public } selected]
                    ? selected switch {
                        IMethodSymbol { RefKind: RefKind.None, Parameters: [] } when PointerReplacement(type, selected.Name, []) is ( { } pointer, null) => pointer,
                        IFieldSymbol when IsSame(selected, hiddenId.Value) => id,
                        _ => null,
                    }
                    : null;

        (string? Library, string? Entry) Import(IMethodSymbol method)
            => !method.IsStatic ? default
                : method.GetDllImportData() is { } native ? (native.ModuleName, native.EntryPointName)
                : FindAttribute(method, library) is { ConstructorArguments: [{ Value: string file }] } attribute ? (file, NamedArgument(attribute, entryOption))
                : default;

        static Diagnostic Finding(Location site, string name, ISymbol counterpart) => Diagnostic.Create(Descriptors.PrivatePointer, site, name, DisplayName(counterpart));

        IEnumerable<Diagnostic> PrivateNames(IMethodSymbol method, CancellationToken cancellation)
            => [
                .. accessor is not null && method is { IsStatic: true, IsExtern: true, ReturnsByRef: false, ReturnsByRefReadonly: false }
                    && accessors.GetOrAdd(method, Target) is (var hidden, { } counterpart, null)
                    ? [Finding(method.Locations[0], hidden, counterpart)] : Array.Empty<Diagnostic>(),
                .. Import(method) is ({ } file, var entry) && Path.GetFileNameWithoutExtension(file) is var libraryName
                    && (string.Equals(libraryName, "rhcommon_c", StringComparison.OrdinalIgnoreCase)
                        || string.Equals(libraryName, "librhcommon_c", StringComparison.OrdinalIgnoreCase))
                    && imports.TryGetValue(entry ?? method.Name, out ISymbol? wrapper)
                    ? [Finding(method.Locations[0], entry ?? method.Name, wrapper)] : Array.Empty<Diagnostic>(),
                .. from attribute in method.Parameters.SelectMany(static parameter => parameter.GetAttributes()).Concat(method.GetReturnTypeAttributes())
                   where IsSame(attribute.AttributeClass, accessorType)
                   from name in attribute.ConstructorArguments.Select(static argument => argument.Value).OfType<string>()
                   from replacement in SelectionTable(name) is { } table ? [table] : Array.Empty<ISymbol>()
                   from argument in (attribute.ApplicationSyntaxReference?.GetSyntax(cancellation) as AttributeSyntax)?.ArgumentList?.Arguments.Take(1) ?? []
                   select Finding(argument.GetLocation(), name, replacement),
            ];

        return [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, analysis) => PrivateNames((IMethodSymbol)symbol, analysis.CancellationToken)),
            new AnalyzerAction.Operation([OperationKind.Invocation], (operation, _)
                => accessor is not null && operation is IInvocationOperation { TargetMethod: { IsExtern: true, IsStatic: true } method } call
                    && accessors.GetOrAdd(method.OriginalDefinition, Target) is (var name, { } counterpart, { } applies) && applies(call)
                    ? [Finding(call.Syntax.GetLocation(), name, counterpart)]
                    : []),
            new AnalyzerAction.MemberReference(typeLookups, (operation, _)
                => operation is IInvocationOperation call && Argument(call, 0) is { ConstantValue: { HasValue: true, Value: string name } } argument
                    && call.Arguments.All(static resolver => resolver.Parameter?.Type.TypeKind is not TypeKind.Delegate || IsNullConstant(resolver.Value))
                    && !IsCapturedAsSyntax(call, host) && SelectionTable(name) is { } counterpart
                    ? [Finding(argument.Syntax.GetLocation(), name, counterpart)]
                    : []),
            new AnalyzerAction.MemberReference(reflectedReads, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } member } read && !IsCapturedAsSyntax(read, host)
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(member) is [IInvocationOperation { Instance: { } owner } lookup]
                    && lookups.TryGetValue(OriginalDeclaration(lookup.TargetMethod), out SymbolKind kind)
                    && flow.ReachingDefinitions(owner) is [ITypeOfOperation { TypeOperand: INamedTypeSymbol type }]
                    && Argument(lookup, 0) is { ConstantValue: { HasValue: true, Value: string name } } argument
                    && ReflectedMember(read, lookup, type, name, kind, flow) is { } counterpart
                    ? [Finding(argument.Syntax.GetLocation(), name, counterpart)]
                    : []),
        ];
    }

    private static string? NamedArgument(AttributeData attribute, ISymbol? option)
        => attribute.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, option?.Name, StringComparison.Ordinal)).Value.Value as string;

    private static bool IsSameReference(ITypeSymbol? left, ITypeSymbol right)
        => left is not null && DocumentationCommentId.CreateReferenceId(left) is { } leftId
        && string.Equals(leftId, DocumentationCommentId.CreateReferenceId(right), StringComparison.Ordinal);

    private static bool IsSameSignature(ImmutableArray<IParameterSymbol> hidden, ImmutableArray<IParameterSymbol> declared)
        => hidden.Length == declared.Length && hidden.Zip(declared, static (left, right) => left.RefKind == right.RefKind && IsSameReference(left.Type, right.Type))
            .All(static isSame => isSame);

    private static (string Type, string Reference, AssemblyIdentity Assembly)? QualifiedName(string name)
        => name.Split([','], 2) is [var type, var assembly] && type.IndexOf('[') < 0
            && assembly.Trim() is var reference && AssemblyIdentity.TryParseDisplayName(reference, out AssemblyIdentity? identity) ? (type.Trim(), reference, identity) : null;
}
