using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Reflection;
using System.Reflection.Metadata;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Interop;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class PrivatePointerRule() : CompilationStartAnalyzer(Descriptors.PrivatePointer) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:Rhino.Runtime.Interop") is not { } interop) return [];

        INamedTypeSymbol? accessor = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute");
        AccessorSignatures signatures = new(host, exact: true);
        INamedTypeSymbol? library = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
        INamedTypeSymbol? flags = host.Type(typeof(BindingFlags));
        INamedTypeSymbol? systemType = host.Type(typeof(Type));
        INamedTypeSymbol? commonObject = host.Type("T:Rhino.Runtime.CommonObject");
        INamedTypeSymbol? geometry = host.Type("T:Rhino.Geometry.GeometryBase");
        ImmutableArray<ISymbol> noTypes = host.Members($"F:{typeof(Type).FullName}.{nameof(Type.EmptyTypes)}");
        object? fieldKind = (host.Member("F:System.Runtime.CompilerServices.UnsafeAccessorKind.Field") as IFieldSymbol)?.ConstantValue;
        object? methodKind = (host.Member("F:System.Runtime.CompilerServices.UnsafeAccessorKind.Method") as IFieldSymbol)?.ConstantValue;
        ISymbol? entryOption = host.Member("P:System.Runtime.InteropServices.LibraryImportAttribute.EntryPoint");
        ISymbol? selections = host.Member("P:Rhino.RhinoDoc.NamedSelections");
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
            let member = host.Member(row.Public)
            where member is not null
            select (row.Entry, Public: member)
        ).ToImmutableDictionary(static row => row.Entry, static row => row.Public, StringComparer.Ordinal);
        ISymbol? id = host.Member("P:Rhino.PlugIns.PlugIn.Id");
        Lazy<ISymbol?> hiddenId = new(() => host.WithPrivateMembers(id?.ContainingType)?.GetMembers("m_id").OfType<IFieldSymbol>().FirstOrDefault());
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
            => selections is not null && TypeName.TryParse(typeName.AsSpan(), out TypeName? type)
                && type is { IsSimple: true, FullName: "Commands.ViewModels.NamedSelectionsViewModel", AssemblyName: { } assembly }
                && string.Equals(assembly.Name, "Commands", StringComparison.OrdinalIgnoreCase)
                && !host.Compilation.ReferencedAssemblyNames.Prepend(host.Compilation.Assembly.Identity)
                    .Any(identity => AssemblyIdentityComparer.Default.ReferenceMatchesDefinition(assembly.FullName, identity))
                ? selections
                : null;

        (IMethodSymbol Public, Func<IInvocationOperation, bool>? When)? PointerReplacement(INamedTypeSymbol receiver, string name, ImmutableArray<IParameterSymbol> inputs)
            => pointers[name].Where(row => BaseTypesAndSelf(receiver).Any(type => signatures.SameType(type, row.Receiver))
                    && (row.Options, inputs) is (false, []) or (true, [{ RefKind: RefKind.None, Type.SpecialType: SpecialType.System_Boolean }]))
                .Take(2).ToImmutableArray() is [var pointer]
                ? (pointer.Public, pointer.Options ? static call => Argument(call, 1)?.ConstantValue.Value is true : null)
                : null;

        (string Name, ISymbol? Public, Func<IInvocationOperation, bool>? When) Target(IMethodSymbol method)
            => method is { IsExtern: true, IsStatic: true }
                && FindAttribute(method, accessor) is { ConstructorArguments: [{ Value: { } value }] } attribute
                && (Equals(value, fieldKind) || Equals(value, methodKind))
                && signatures.Parameters(method) is [{ Type: INamedTypeSymbol receiver }, ..] parameters
                && IsRhinoType(receiver) && host.WithPrivateMembers(receiver) is { } declaring
                && signatures.TypeOf(method) is { } result
                && signatures.Name(method, attribute) is var name
                && declaring.GetMembers(name).Where(candidate => !candidate.IsStatic && candidate.DeclaredAccessibility is not Accessibility.Public
                    && (Equals(value, fieldKind) ? candidate is IFieldSymbol : candidate is IMethodSymbol { MethodKind: not MethodKind.Constructor })
                    && signatures.Matches(candidate, method, parameters, result)).Take(2).ToImmutableArray() is [var target]
                    ? target switch {
                        IFieldSymbol when IsSame(target, hiddenId.Value)
                            => (name, id, static call => !IsWrite(call) && call.Syntax.Parent is not RefExpressionSyntax && ExplicitParent(call) is not IAddressOfOperation),
                        IMethodSymbol { RefKind: RefKind.None, Parameters: var inputs }
                            when PointerReplacement(receiver, name, inputs) is (var publicMethod, var when)
                            => (name, publicMethod, when),
                        IMethodSymbol { RefKind: RefKind.None, Parameters.IsEmpty: true } when signatures.SameType(receiver, commonObject)
                            && pointers[name].Where(row => !row.Options && IsSame(row.Receiver, geometry)).ToImmutableArray() is [{ Public: var geometryPointer }]
                            => (name, geometryPointer, call => Argument(call, 0) is { } argument && SkipConversions(argument) is { Type: { } type, SemanticModel: { } model } input
                                && InheritsFrom(type, geometry) && model.GetTypeInfo(input.Syntax, token).Nullability.FlowState is NullableFlowState.NotNull),
                        _ => (name, null, null),
                    }
                    : (method.Name, null, null);

        ISymbol? ReflectedMember(IInvocationOperation read, IInvocationOperation lookup, INamedTypeSymbol type, string name, SymbolKind kind, DataFlow flow)
            => lookup.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, flags))?.Value is { } options
                && flow.ReachingDefinitions(options) is [{ ConstantValue.Value: int bits }]
                && (BindingFlags)bits is var binding && binding.HasFlag(BindingFlags.NonPublic | BindingFlags.Instance)
                && Argument(read, 0) is { } instance && IsRhinoType(type) && BaseTypesAndSelf(SkipConversions(instance).Type).Any(owner => signatures.SameType(owner, type))
                && host.WithPrivateMembers(type) is { } declaring
                && (binding.HasFlag(BindingFlags.DeclaredOnly) ? [declaring] : BaseTypesAndSelf(declaring))
                    .SelectMany(owner => binding.HasFlag(BindingFlags.IgnoreCase)
                        ? owner.GetMembers().Where(member => string.Equals(member.Name, name, StringComparison.OrdinalIgnoreCase)) : owner.GetMembers(name))
                    .Where(member => member.Kind == kind && !member.IsStatic
                        && (binding.HasFlag(BindingFlags.Public) || member.DeclaredAccessibility is not Accessibility.Public)
                        && (IsSame(member.ContainingType, declaring) || member.DeclaredAccessibility is not Accessibility.Private)
                        && (member is not IMethodSymbol method || AcceptsSignature(lookup, method, flow)))
                    .Take(2).ToImmutableArray() is [{ DeclaredAccessibility: not Accessibility.Public } selected]
                    ? selected switch {
                        IMethodSymbol { RefKind: RefKind.None, Parameters: [] } when PointerReplacement(type, selected.Name, []) is ( { } pointer, null) => pointer,
                        IFieldSymbol when IsSame(selected, hiddenId.Value) => id,
                        _ => null,
                    }
                    : null;

        bool AcceptsSignature(IInvocationOperation lookup, IMethodSymbol method, DataFlow flow)
            => lookup.Arguments.FirstOrDefault(argument => argument.Parameter?.Type is IArrayTypeSymbol array && IsSame(array.ElementType, systemType))?.Value switch {
                null => true,
                { } types when flow.ReachingDefinitions(types) is [var source] => source switch {
                    _ when IsOneOf(TargetSymbol(source), noTypes) => method.Parameters.IsEmpty,
                    ICollectionExpressionOperation or IArrayCreationOperation { Initializer: not null } => InitializedElements(source)
                        is var supplied && supplied.Length == method.Parameters.Length && method.Parameters.All(parameter
                            => parameter.RefKind is RefKind.None && flow.ReachingDefinitions(supplied[parameter.Ordinal]) is [ITypeOfOperation { TypeOperand: { } type }]
                                && signatures.SameType(parameter.Type, type)),
                    _ => false,
                },
                _ => false,
            };

        static bool UsesDefaultResolution(IInvocationOperation lookup)
            => lookup.Arguments.All(static argument => argument.Parameter?.Type.TypeKind is not TypeKind.Delegate || IsNullConstant(argument.Value));

        INamedTypeSymbol? ReflectedType(IOperation owner, ISymbol enclosing, DataFlow flow)
            => flow.ReachingDefinitions(owner) switch {
                [ITypeOfOperation { TypeOperand: INamedTypeSymbol type }] => type,
                [IInvocationOperation lookup] when IsOneOf(lookup.TargetMethod, typeLookups) && UsesDefaultResolution(lookup)
                    && enclosing is IMethodSymbol context
                    && Argument(lookup, 0)?.ConstantValue.Value is string name
                    && TypeName.TryParse(name.AsSpan(), out TypeName? parsed) && host.Resolve(parsed, context) is INamedTypeSymbol resolved
                    && (parsed.AssemblyName is not null || IsSame(resolved.ContainingAssembly, context.ContainingAssembly)
                        || IsSame(resolved.ContainingAssembly, systemType?.ContainingAssembly)) => resolved,
                _ => null,
            };

        bool IsRhinoType(INamedTypeSymbol type)
            => type.TypeKind is not TypeKind.Error && !IsInSource(type) && type.ContainingAssembly.Identity.Equals(interop.ContainingAssembly.Identity);

        (string? Library, string? Entry) Import(IMethodSymbol method)
            => !method.IsStatic ? default
                : method.GetDllImportData() is { } native ? (native.ModuleName, native.EntryPointName)
                : FindAttribute(method, library) is { ConstructorArguments: [{ Value: string file }] } attribute ? (file, attribute.Option(entryOption).Value as string)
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
                   where IsSame(attribute.AttributeClass, signatures.TypeAttribute)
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
                => operation is IInvocationOperation call && Argument(call, 0) is { ConstantValue.Value: string name } argument
                    && UsesDefaultResolution(call)
                    && !IsCapturedAsSyntax(call, host) && SelectionTable(name) is { } counterpart
                    ? [Finding(argument.Syntax.GetLocation(), name, counterpart)]
                    : []),
            new AnalyzerAction.MemberReference(reflectedReads, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } member } read && !IsCapturedAsSyntax(read, host)
                    && host.Flow(analysis) is var flow
                    && flow.ReachingDefinitions(member) is [IInvocationOperation { Instance: { } owner } lookup]
                    && lookups.TryGetValue(OriginalDeclaration(lookup.TargetMethod), out SymbolKind kind)
                    && ReflectedType(owner, analysis.ContainingSymbol, flow) is { } type
                    && Argument(lookup, 0) is { ConstantValue.Value: string name } argument
                    && ReflectedMember(read, lookup, type, name, kind, flow) is { } counterpart
                    ? [Finding(argument.Syntax.GetLocation(), name, counterpart)]
                    : []),
        ];
    }
}
