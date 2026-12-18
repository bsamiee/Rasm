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
        if (host.Type("T:Rhino.Runtime.Interop") is null) return [];

        INamedTypeSymbol? accessor = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute");
        INamedTypeSymbol? accessorType = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");
        INamedTypeSymbol? library = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
        INamedTypeSymbol? flags = host.Type(typeof(BindingFlags));
        ImmutableDictionary<object, (SymbolKind Kind, bool Static)> kinds = (
            from row in new[] {
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.Method", Kind: SymbolKind.Method, Static: false),
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.StaticMethod", Kind: SymbolKind.Method, Static: true),
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.Field", Kind: SymbolKind.Field, Static: false),
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.StaticField", Kind: SymbolKind.Field, Static: true),
            }
            from value in host.Members(row.Id).OfType<IFieldSymbol>().Select(static kind => kind.ConstantValue).OfType<object>()
            select (Value: value, Shape: (row.Kind, row.Static))
        ).ToImmutableDictionary(static row => row.Value, static row => row.Shape);
        ISymbol? nameOption = accessor?.GetMembers("Name").SingleOrDefault();
        ISymbol? entryOption = library?.GetMembers("EntryPoint").SingleOrDefault();
        ISymbol? selections = host.Members("P:Rhino.RhinoDoc.NamedSelections").SingleOrDefault();
        ILookup<string, (IMethodSymbol Public, INamedTypeSymbol Receiver, Func<IInvocationOperation, bool>? When)> pointers = (
            from row in new (string Name, Func<IInvocationOperation, bool>? When, ImmutableArray<ISymbol> Members)[] {
                (Name: "ConstPointer", When: null,
                    Members: host.Members("O:Rhino.Runtime.Interop.NativeGeometryConstPointer", "O:Rhino.Runtime.Interop.RhinoObjectConstPointer")),
                (Name: "NonConstPointer", When: null, Members: host.Members(
                    "O:Rhino.Runtime.Interop.NativeGeometryNonConstPointer", "O:Rhino.Runtime.Interop.NativeNonConstPointer", "O:Rhino.Runtime.Interop.PlugInPointer")),
                (Name: "ConstPointer", When: static call => Argument(call, 1)?.ConstantValue is { HasValue: true, Value: true },
                    Members: host.Members("O:Rhino.Runtime.Interop.FileReadOptionsConstPointer", "O:Rhino.Runtime.Interop.FileWriteOptionsConstPointer")),
            }
            from method in row.Members.OfType<IMethodSymbol>()
            where method.Parameters is [{ Type: INamedTypeSymbol }]
            select (row.Name, Public: method, Receiver: (INamedTypeSymbol)method.Parameters[0].Type, row.When)
        ).ToLookup(
            static row => row.Name,
            static (IMethodSymbol Public, INamedTypeSymbol Receiver, Func<IInvocationOperation, bool>? When) (row) => (row.Public, row.Receiver, row.When),
            StringComparer.Ordinal);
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
        ImmutableDictionary<ISymbol, SymbolKind> lookups = (
            from row in new[] {
                (Name: nameof(Type.GetField), Kind: SymbolKind.Field), (Name: nameof(Type.GetProperty), Kind: SymbolKind.Property),
                (Name: nameof(Type.GetMethod), Kind: SymbolKind.Method),
            }
            from method in host.Members($"O:{typeof(Type).FullName}.{row.Name}").OfType<IMethodSymbol>()
            where method.Parameters is [{ Type.SpecialType: SpecialType.System_String }, ..]
            select (Member: (ISymbol)method, row.Kind)
        ).ToImmutableDictionary(static row => row.Member, static row => row.Kind, SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> reflectedReads = host.Members(
            $"O:{typeof(FieldInfo).FullName}.{nameof(FieldInfo.GetValue)}", $"O:{typeof(PropertyInfo).FullName}.{nameof(PropertyInfo.GetValue)}",
            $"O:{typeof(MethodBase).FullName}.{nameof(MethodBase.Invoke)}");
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
            => type.OriginalDefinition.GetDocumentationCommentId() is { } declaration
                ? DocumentationCommentId.GetFirstSymbolForDeclarationId(declaration, host.AllMetadata) as INamedTypeSymbol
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
                    && (row.When, inputs) is (null, []) or (not null, [{ RefKind: RefKind.None, Type.SpecialType: SpecialType.System_Boolean }]))
                .Take(2).ToImmutableArray() is [var pointer]
                ? (pointer.Public, pointer.When)
                : null;

        (string Name, ISymbol? Public, Func<IInvocationOperation, bool>? When) Target(IMethodSymbol method)
            => method is { IsExtern: true, IsStatic: true, Parameters: [var instance, ..] }
                && FindAttribute(method, accessor) is { ConstructorArguments: [{ Value: { } value }] } attribute && kinds.TryGetValue(value, out (SymbolKind Kind, bool Static) shape)
                && Receiver(instance) is { } receiver && !IsInSource(receiver) && WithPrivateMembers(receiver) is { } declaring
                && (NamedArgument(attribute, nameOption) ?? method.Name) is var name
                && BaseTypesAndSelf(declaring).SelectMany(owner => owner.GetMembers(name)).FirstOrDefault(candidate
                    => candidate.DeclaredAccessibility is not Accessibility.Public && candidate.Kind == shape.Kind && candidate.IsStatic == shape.Static
                        && IsSameReference(MemberType(candidate), method.ReturnType) && candidate switch {
                            IFieldSymbol => method.Parameters.Length is 1 && (method.ReturnsByRef || method.ReturnsByRefReadonly),
                            IMethodSymbol hidden => hidden.RefKind == method.RefKind && IsSameSignature(hidden.Parameters, method.Parameters.RemoveAt(0)),
                            _ => false,
                        }) is { } target
                    ? target switch {
                        IFieldSymbol
                            => (name, Replacement(target, id), static call => !IsWrite(call) && call.Syntax.Parent is not RefExpressionSyntax && ExplicitParent(call) is not IAddressOfOperation),
                        IMethodSymbol { RefKind: RefKind.None, IsStatic: false, Parameters: var inputs }
                            when PointerReplacement(receiver, name, inputs) is (var publicMethod, var when)
                            => (name, publicMethod, when),
                        _ => (name, null, null),
                    }
                    : (method.Name, null, null);

        ISymbol? ReflectedMember(IInvocationOperation read, IInvocationOperation lookup, ITypeSymbol type, string name, SymbolKind kind)
            => lookup.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, flags))?.Value.ConstantValue is { HasValue: true, Value: int bits }
                && (BindingFlags)bits is var binding && binding.HasFlag(BindingFlags.NonPublic) && WithPrivateMembers(type) is { } declaring
                && (binding.HasFlag(BindingFlags.DeclaredOnly) ? [declaring] : BaseTypesAndSelf(declaring))
                    .SelectMany(owner => owner.GetMembers()).Where(member => member.Kind == kind
                        && string.Equals(member.Name, name, binding.HasFlag(BindingFlags.IgnoreCase) ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal)
                        && binding.HasFlag(member.IsStatic ? BindingFlags.Static : BindingFlags.Instance)
                        && (IsSame(member.ContainingType, declaring) || (!member.IsStatic && member.DeclaredAccessibility is not Accessibility.Private)))
                    .Take(2).ToImmutableArray() is [{ DeclaredAccessibility: not Accessibility.Public } selected]
                && (selected.IsStatic || (Argument(read, 0) is { } instance && BaseTypesAndSelf(SkipConversions(instance).Type).Any(receiver => IsSame(type, receiver))))
                    ? selected switch {
                        IMethodSymbol { RefKind: RefKind.None, IsStatic: false, Parameters: { IsEmpty: true } inputs } when type is INamedTypeSymbol receiver
                            && PointerReplacement(receiver, selected.Name, inputs) is ( { } publicMethod, null) => publicMethod,
                        _ => Replacement(selected, id),
                    }
                    : null;

        (string? Library, string? Entry) Import(IMethodSymbol method)
            => !method.IsStatic ? default
                : method.GetDllImportData() is { } native ? (native.ModuleName, native.EntryPointName)
                : FindAttribute(method, library) is { ConstructorArguments: [{ Value: string file }] } attribute ? (file, NamedArgument(attribute, entryOption))
                : default;

        IEnumerable<(Location Site, string Name, ISymbol Public)> PrivateNames(IMethodSymbol method, CancellationToken cancellation)
            => [
                .. accessor is not null && method is { IsStatic: true, IsExtern: true, ReturnsByRef: false, ReturnsByRefReadonly: false }
                    && accessors.GetOrAdd(method, Target) is (var hidden, { } counterpart, null)
                    ? [(method.Locations[0], hidden, counterpart)]
                    : Array.Empty<(Location, string, ISymbol)>(),
                .. Import(method) is ({ } file, var entry) && Path.GetFileNameWithoutExtension(file) is var libraryName
                    && (string.Equals(libraryName, "rhcommon_c", StringComparison.OrdinalIgnoreCase)
                        || string.Equals(libraryName, "librhcommon_c", StringComparison.OrdinalIgnoreCase))
                    && imports.TryGetValue(entry ?? method.Name, out ISymbol? wrapper)
                    ? [(method.Locations[0], entry ?? method.Name, wrapper)]
                    : Array.Empty<(Location, string, ISymbol)>(),
                .. accessorType is not null && selections is not null
                    ? from attribute in method.Parameters.SelectMany(static parameter => parameter.GetAttributes()).Concat(method.GetReturnTypeAttributes())
                      where IsSame(attribute.AttributeClass, accessorType)
                      from name in attribute.ConstructorArguments.Select(static argument => argument.Value).OfType<string>()
                      from replacement in SelectionTable(name) is { } table ? [table] : Array.Empty<ISymbol>()
                      from argument in (attribute.ApplicationSyntaxReference?.GetSyntax(cancellation) as AttributeSyntax)?.ArgumentList?.Arguments.Take(1) ?? []
                      select (argument.GetLocation(), name, replacement)
                    : [],
            ];

        return [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, analysis)
                => symbol is IMethodSymbol method
                    ? from row in PrivateNames(method, analysis.CancellationToken)
                      select Diagnostic.Create(Descriptors.PrivatePointer, row.Site, row.Name, DisplayName(row.Public))
                    : []),
            .. accessor is not null
                ? [new AnalyzerAction.Operation([OperationKind.Invocation], (operation, _)
                    => operation is IInvocationOperation { TargetMethod: { IsExtern: true, IsStatic: true } method } call
                        && accessors.GetOrAdd(method.OriginalDefinition, Target) is (var name, { } counterpart, { } applies) && applies(call)
                        ? [Diagnostic.Create(Descriptors.PrivatePointer, call.Syntax.GetLocation(), name, DisplayName(counterpart))]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
            .. selections is not null && !typeLookups.IsEmpty
                ? [new AnalyzerAction.MemberReference(typeLookups, (operation, _)
                    => operation is IInvocationOperation call && Argument(call, 0) is { ConstantValue: { HasValue: true, Value: string name } } argument
                        && call.Arguments.All(static resolver => resolver.Parameter?.Type.TypeKind is not TypeKind.Delegate
                            || resolver.Value.ConstantValue is { HasValue: true, Value: null })
                        && !IsCapturedAsSyntax(call, host) && SelectionTable(name) is { } counterpart
                        ? [Diagnostic.Create(Descriptors.PrivatePointer, argument.Syntax.GetLocation(), name, DisplayName(counterpart))]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
            .. !reflectedReads.IsEmpty && !lookups.IsEmpty && flags is not null
                ? [new AnalyzerAction.MemberReference(reflectedReads, (operation, analysis)
                    => operation is IInvocationOperation { Instance: { } member } read && !IsCapturedAsSyntax(read, host)
                        && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(member)
                            is [IInvocationOperation { Instance: ITypeOfOperation { TypeOperand: var type } } lookup]
                        && lookups.TryGetValue(OriginalDeclaration(lookup.TargetMethod), out SymbolKind kind)
                        && Argument(lookup, 0) is { ConstantValue: { HasValue: true, Value: string name } } argument
                        && ReflectedMember(read, lookup, type, name, kind) is { } counterpart
                        ? [Diagnostic.Create(Descriptors.PrivatePointer, argument.Syntax.GetLocation(), name, DisplayName(counterpart))]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
        ];
    }

    private static string? NamedArgument(AttributeData attribute, ISymbol? option)
        => attribute.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, option?.Name, StringComparison.Ordinal)).Value.Value as string;

    private static ISymbol? Replacement(ISymbol target, ISymbol? id) => target.GetDocumentationCommentId() is "F:Rhino.PlugIns.PlugIn.m_id" ? id : null;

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
