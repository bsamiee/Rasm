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
        INamedTypeSymbol? accessor = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute");
        INamedTypeSymbol? typed = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");
        INamedTypeSymbol? library = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
        INamedTypeSymbol? flags = host.Type(typeof(BindingFlags));
        if (host.Type("T:Rhino.Runtime.Interop") is null)
            return [];

        ImmutableDictionary<object, (SymbolKind Kind, bool Static)> kinds = (
            from row in new[] {
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.Method", Kind: SymbolKind.Method, Static: false),
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.StaticMethod", Kind: SymbolKind.Method, Static: true),
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.Field", Kind: SymbolKind.Field, Static: false),
                (Id: "F:System.Runtime.CompilerServices.UnsafeAccessorKind.StaticField", Kind: SymbolKind.Field, Static: true),
            }
            from value in host.Members(row.Id).OfType<IFieldSymbol>().Select(static item => item.ConstantValue).OfType<object>()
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
        ImmutableArray<ISymbol> values = host.Members(
            $"O:{typeof(FieldInfo).FullName}.{nameof(FieldInfo.GetValue)}", $"O:{typeof(PropertyInfo).FullName}.{nameof(PropertyInfo.GetValue)}",
            $"O:{typeof(MethodBase).FullName}.{nameof(MethodBase.Invoke)}");
        ImmutableArray<ISymbol> types = [
            .. host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetType)}").OfType<IMethodSymbol>()
                .Where(static method => method is { IsStatic: true, Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] }),
        ];
        ConcurrentDictionary<IMethodSymbol, (string Name, ISymbol? Public, Func<IInvocationOperation, bool>? When)> accessors = new(SymbolEqualityComparer.Default);

        string? NameLocation(AttributeData mark, ISymbol? option)
            => option is null ? null : mark.NamedArguments.FirstOrDefault(held => string.Equals(held.Key, option.Name, StringComparison.Ordinal)).Value.Value as string;
        ISymbol? Selection(string name)
            => selections is not null && Qualified(name) is ("Commands.ViewModels.NamedSelectionsViewModel", var reference, var assembly)
                && string.Equals(assembly.Name, "Commands", StringComparison.OrdinalIgnoreCase)
                && host.Compilation.ReferencedAssemblyNames.All(identity => !AssemblyIdentityComparer.Default.ReferenceMatchesDefinition(reference, identity))
                ? selections
                : null;
        (string Name, ISymbol? Public, Func<IInvocationOperation, bool>? When) Bound(IMethodSymbol method)
            => method is { IsExtern: true, IsStatic: true, Parameters: [var carrier, ..] }
                && FindAttribute(method, accessor) is { ConstructorArguments: [{ Value: { } value }] } mark && kinds.TryGetValue(value, out (SymbolKind Kind, bool Static) shape)
                && (FindAttribute(carrier, typed) is { ConstructorArguments: [{ Value: string stated }] }
                    ? Qualified(stated) is (var metadata, var reference, _)
                        ? host.Compilation.GetTypesByMetadataName(metadata)
                            .FirstOrDefault(type => AssemblyIdentityComparer.Default.ReferenceMatchesDefinition(reference, type.ContainingAssembly.Identity))
                        : null
                    : carrier.Type as INamedTypeSymbol) is { } receiver && !IsInSource(receiver)
                && (NameLocation(mark, nameOption) ?? method.Name) is var name
                && receiver.GetDocumentationCommentId() is { } declaration
                && DocumentationCommentId.GetFirstSymbolForDeclarationId(declaration, host.Whole) is INamedTypeSymbol imported
                && BaseTypesAndSelf(imported).SelectMany(owner => owner.GetMembers(name)).FirstOrDefault(candidate
                    => candidate.DeclaredAccessibility is not Accessibility.Public && candidate.Kind == shape.Kind && candidate.IsStatic == shape.Static
                        && CrossType(MemberType(candidate), method.ReturnType) && candidate switch {
                            IFieldSymbol => method.Parameters.Length is 1 && method.ReturnsByRef,
                            IMethodSymbol hidden => hidden.RefKind == method.RefKind && Signature(hidden.Parameters, method.Parameters.RemoveAt(0)),
                            _ => false,
                        }) is { } target
                    ? target switch {
                        IFieldSymbol
                            => (name, Replacement(target, id), static call => !IsWrite(call) && ExplicitParent(call) is IBinaryOperation or IUnaryOperation or IConversionOperation),
                        IMethodSymbol { RefKind: RefKind.None, Parameters: var inputs } when !target.IsStatic
                            && pointers[name].Where(row => InheritsFrom(receiver, row.Receiver) && (row.When is null
                                ? inputs.IsEmpty
                                : inputs is [{ RefKind: RefKind.None, Type.SpecialType: SpecialType.System_Boolean }])).Take(2).ToImmutableArray() is [var pointer]
                            => (name, pointer.Public, pointer.When),
                        _ => (name, null, null),
                    }
                    : (method.Name, null, null);
        ISymbol? Reflected(IInvocationOperation read, IInvocationOperation lookup, ITypeSymbol type, string name, SymbolKind kind)
            => lookup.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, flags))?.Value.ConstantValue is { HasValue: true, Value: int bits }
                && (BindingFlags)bits is var entered && entered.HasFlag(BindingFlags.NonPublic)
                && type.OriginalDefinition.GetDocumentationCommentId() is { } declaration
                && DocumentationCommentId.GetFirstSymbolForDeclarationId(declaration, host.Whole) is INamedTypeSymbol imported
                && (entered.HasFlag(BindingFlags.DeclaredOnly) ? Enumerable.Repeat<ITypeSymbol>(imported, 1) : BaseTypesAndSelf(imported))
                    .SelectMany(owner => entered.HasFlag(BindingFlags.IgnoreCase)
                        ? owner.GetMembers().Where(member => string.Equals(member.Name, name, StringComparison.OrdinalIgnoreCase))
                        : owner.GetMembers(name))
                    .Where(member => member.Kind == kind
                        && entered.HasFlag(member.IsStatic ? BindingFlags.Static : BindingFlags.Instance)
                        && (IsSame(member.ContainingType, imported) || (!member.IsStatic && member.DeclaredAccessibility is not Accessibility.Private)))
                    .Take(2).ToImmutableArray() is [var selected]
                && selected.DeclaredAccessibility is not Accessibility.Public
                && (selected.IsStatic || (Argument(read, 0) is { } operand && BaseTypesAndSelf(SkipConversions(operand).Type).Any(receiver => CrossType(type, receiver))))
                    ? Replacement(selected, id) : null;
        IEnumerable<(Location? Site, string? Name, ISymbol? Public)> Declared(IMethodSymbol method, CancellationToken cancelled)
            => new (Location? Site, string? Name, ISymbol? Public)[] {
                method is { IsStatic: true, IsExtern: true, ReturnsByRef: false, ReturnsByRefReadonly: false }
                    && accessors.GetOrAdd(method, Bound) is (var hidden, var alternate, null) ? (method.Locations[0], hidden, alternate) : default,
                (method.GetDllImportData() is { ModuleName: { } module } native ? (Module: module, Entry: native.EntryPointName)
                    : FindAttribute(method, library) is { ConstructorArguments: [{ Value: string file }] } mark ? (Module: file, Entry: NameLocation(mark, entryOption))
                    : default) is { Module: { } imported } import
                    && string.Equals(Path.GetFileNameWithoutExtension(imported), "rhcommon_c", StringComparison.OrdinalIgnoreCase)
                    && (import.Entry ?? method.Name) is var entry && imports.TryGetValue(entry, out ISymbol? member) ? (method.Locations[0], entry, member) : default,
            }.Concat(
                from attribute in method.Parameters.SelectMany(static parameter => parameter.GetAttributes()).Concat(method.GetReturnTypeAttributes())
                where IsSame(attribute.AttributeClass, typed)
                from name in attribute.ConstructorArguments.Select(static argument => argument.Value).OfType<string>()
                from given in (attribute.ApplicationSyntaxReference?.GetSyntax(cancelled) as AttributeSyntax)?.ArgumentList?.Arguments.Take(1) ?? []
                select ((Location?)given.GetLocation(), (string?)name, Selection(name)));

        return [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, analysis) => {
                foreach ((Location? site, string? name, ISymbol? counterpart) in symbol is IMethodSymbol method ? Declared(method, analysis.CancellationToken) : [])
                    if (counterpart is not null)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PrivatePointer, site, name, DisplayName(counterpart)));
            }),
            new AnalyzerAction.Operation([OperationKind.Invocation], (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod: { IsExtern: true } method } call
                    && accessors.GetOrAdd(method.OriginalDefinition, Bound) is (var privateName, { } alternate, { } applies) && applies(call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PrivatePointer, call.Syntax.GetLocation(), privateName, DisplayName(alternate)));
            }),
            new AnalyzerAction.MemberReference(types, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 0) is { ConstantValue: { HasValue: true, Value: string name } } given
                    && call.Arguments.All(static argument => argument.Parameter?.Type.TypeKind is not TypeKind.Delegate
                        || argument.Value.ConstantValue is { HasValue: true, Value: null })
                    && !IsCapturedAsSyntax(call, host) && Selection(name) is { } alternate)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PrivatePointer, given.Syntax.GetLocation(), name, DisplayName(alternate)));
            }),
            new AnalyzerAction.MemberReference(values, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } instance } read && !IsCapturedAsSyntax(read, host)
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(instance) is [IInvocationOperation lookup]
                    && lookup.Instance is ITypeOfOperation { TypeOperand: var target }
                    && lookups.TryGetValue(OriginalDeclaration(lookup.TargetMethod), out SymbolKind kind)
                    && Argument(lookup, 0) is { ConstantValue: { HasValue: true, Value: string name } } given
                    && Reflected(read, lookup, target, name, kind) is { } alternate)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PrivatePointer, given.Syntax.GetLocation(), name, DisplayName(alternate)));
            }),
        ];
    }

    private static ISymbol? Replacement(ISymbol target, ISymbol? id) => id is not null && target.GetDocumentationCommentId() is "F:Rhino.PlugIns.PlugIn.m_id" ? id : null;

    private static bool CrossType(ITypeSymbol? left, ITypeSymbol right)
        => left is not null && string.Equals(DocumentationCommentId.CreateReferenceId(left), DocumentationCommentId.CreateReferenceId(right), StringComparison.Ordinal);

    private static bool Signature(ImmutableArray<IParameterSymbol> declared, ImmutableArray<IParameterSymbol> supplied)
        => declared.Length == supplied.Length && declared.Zip(supplied, static (left, right) => left.RefKind == right.RefKind && CrossType(left.Type, right.Type))
            .All(static same => same);

    private static (string Type, string Reference, AssemblyIdentity Assembly)? Qualified(string name)
        => name.Split([','], 2) is [var type, var assembly] && !type.Contains('[')
            && assembly.Trim() is var reference && AssemblyIdentity.TryParseDisplayName(reference, out AssemblyIdentity? identity) ? (type.Trim(), reference, identity) : null;
}
