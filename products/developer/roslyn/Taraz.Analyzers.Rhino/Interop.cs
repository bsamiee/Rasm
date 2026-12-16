using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class PrivatePointerRule() : RuleSource(Descriptors.s_privatePointer) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        Bindings bindings = host.Table(static held => new Bindings(held));
        void Named(string? name, Location site, Action<Diagnostic> report) {
            if (bindings.Selection(name, sdk) is { } selection)
                report(Diagnostic.Create(Descriptors.s_privatePointer, site, name, Label(selection)));
        }

        return sdk.Document is null ? [] : [
            new Rule.Type(scope => {
                if (scope.Symbol is INamedTypeSymbol owner
                    && owner.GetMembers().OfType<IMethodSymbol>().Select(accessor => bindings.Bound(accessor, sdk)).OfType<Binding>().ToImmutableArray() is { IsEmpty: false } bound) {
                    ConcurrentDictionary<ISymbol, bool> written = new(SymbolEqualityComparer.Default);
                    scope.RegisterOperationAction(analysis => {
                        if (analysis.Operation is IInvocationOperation call && Written(call) && bound.Any(binding => Same(binding.Accessor, call.TargetMethod)))
                            written.TryAdd(call.TargetMethod.OriginalDefinition, value: true);
                    }, OperationKind.Invocation);
                    scope.RegisterSymbolEndAction(end => {
                        foreach (Binding binding in bound.Where(binding => !written.ContainsKey(binding.Accessor)))
                            end.ReportDiagnostic(Diagnostic.Create(Descriptors.s_privatePointer, binding.Accessor.Locations[0], binding.Name, Label(binding.Counterpart)));
                    });
                }
            }),
            new Rule.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is IMethodSymbol method) {
                    foreach (AttributeData mark in method.Parameters.SelectMany(static parameter => parameter.GetAttributes()).Concat(method.GetReturnTypeAttributes())
                        .Where(held => Same(held.AttributeClass, bindings.Typed)))
                        if (mark is { ConstructorArguments: [{ Value: string name }], ApplicationSyntaxReference: { } applied }
                            && applied.GetSyntax(analysis.CancellationToken) is AttributeSyntax { ArgumentList.Arguments: [var given, ..] })
                            Named(name, given.GetLocation(), analysis.ReportDiagnostic);

                    if (bindings.Imported(method) is { } entry && bindings.Interop is { } interop)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_privatePointer, method.Locations[0], entry, interop.ToDisplayString()));
                }
            }),
            new Rule.Call(bindings.Lookups, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 0) is { ConstantValue: { HasValue: true, Value: string name } } given && !Quoted(call, host))
                    Named(name, given.Syntax.GetLocation(), analysis.ReportDiagnostic);
            }),
            new Rule.Call(bindings.Reflections, (found, analysis) => {
                if (found is IInvocationOperation { Instance: ITypeOfOperation { TypeOperand: var target } } call
                    && Argument(call, 0) is { ConstantValue: { HasValue: true, Value: string name } } given && bindings.Reflected(target, name) is { } counterpart)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_privatePointer, given.Syntax.GetLocation(), name, Label(counterpart)));
            }),
        ];
    }

    private sealed record Binding(IMethodSymbol Accessor, string Name, ISymbol Counterpart);

    private sealed record Bindings(Host Host) {
        private const string Native = "rhcommon_c";

        private readonly INamedTypeSymbol? _accessor = Host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute");

        private readonly INamedTypeSymbol? _library = Host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");

        private readonly ImmutableArray<ISymbol> _constructor = Host.Members("F:System.Runtime.CompilerServices.UnsafeAccessorKind.Constructor");

        private readonly ImmutableArray<ISymbol> _statics = Host.Members(
            "F:System.Runtime.CompilerServices.UnsafeAccessorKind.StaticMethod", "F:System.Runtime.CompilerServices.UnsafeAccessorKind.StaticField");

        internal INamedTypeSymbol? Typed { get; } = Host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");

        internal INamedTypeSymbol? Interop { get; } = Host.Type("T:Rhino.Runtime.Interop");

        internal ImmutableArray<IAssemblySymbol> Hosted { get; } = [
            .. Host.Members("T:Rhino.RhinoDoc", "T:Rhino.UI.Dialogs", "T:Grasshopper2.Components.Component").Select(static owner => owner.ContainingAssembly).Distinct(SymbolEqualityComparer.Default).OfType<IAssemblySymbol>(),
        ];

        internal ImmutableArray<ISymbol> Reflections { get; } = [
            .. Host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetField)}", $"O:{typeof(Type).FullName}.{nameof(Type.GetProperty)}", $"O:{typeof(Type).FullName}.{nameof(Type.GetMethod)}")
                .Where(static member => member is IMethodSymbol { IsStatic: false, Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] }),
        ];

        internal ISymbol? Reflected(ITypeSymbol target, string name)
            => Hosted.Contains(target.ContainingAssembly, SymbolEqualityComparer.Default)
            && DocumentationCommentId.CreateDeclarationId(target.OriginalDefinition) is { } id && DocumentationCommentId.GetFirstSymbolForDeclarationId(id, Host.Whole) is ITypeSymbol held
            && Bases(held).SelectMany(owner => owner.GetMembers(name)).FirstOrDefault(static member => member.DeclaredAccessibility is not Accessibility.Public) is { } hidden
            && Yielded(hidden) is { } result && DocumentationCommentId.GetFirstSymbolForReferenceId(DocumentationCommentId.CreateReferenceId(result), Host.Compilation) is ITypeSymbol yielded
                ? Public(target, name, yielded, hidden.IsStatic)
                : null;

        internal ImmutableArray<ISymbol> Lookups { get; } = [
            .. Host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetType)}")
                .Where(static member => member is IMethodSymbol { IsStatic: true, Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] }),
        ];

        internal Binding? Bound(IMethodSymbol accessor, RhinoSdk sdk)
            => Marked(accessor, _accessor) is { ConstructorArguments: [{ Value: var kind }] } mark
                && !Kind(kind, _constructor) && accessor.Parameters is [var carrier]
                && (Carried(carrier) ?? carrier.Type) is var target && !Sourced(target) && Hosted.Contains(target.ContainingAssembly, SymbolEqualityComparer.Default)
                && (mark.NamedArguments.FirstOrDefault(static named => named.Key is "Name").Value.Value as string ?? accessor.Name) is var name
                && Private(target, name)
                && (accessor.ReturnType.SpecialType is SpecialType.System_IntPtr ? Pointer(target, name, sdk) : Public(target, name, accessor.ReturnType, Kind(kind, _statics))) is { } counterpart
                ? new(accessor, name, counterpart)
                : null;

        internal ISymbol? Selection(string? name, RhinoSdk sdk)
            => Qualified(name) is ( { } type, { } assembly) && type.IndexOf('[') < 0
                && Host.Compilation.ReferencedAssemblyNames.All(identity => !string.Equals(identity.Name, assembly, StringComparison.OrdinalIgnoreCase))
                && sdk.NamedSelections.FirstOrDefault() is { } selections
                && type.Split('.', '+')[^1].StartsWith(selections.Name.TrimEnd('s'), StringComparison.Ordinal)
                    ? selections : null;

        internal string? Imported(IMethodSymbol method)
            => (method.GetDllImportData() is { ModuleName: { } module } data ? (Module: module, Entry: data.EntryPointName)
                : Marked(method, _library) is { ConstructorArguments: [{ Value: string library }] } mark
                    ? (Module: library, Entry: mark.NamedArguments.FirstOrDefault(static named => named.Key is "EntryPoint").Value.Value as string)
                    : default) is { Module: { } found } import
                && string.Equals(Path.GetFileNameWithoutExtension(found), Native, StringComparison.OrdinalIgnoreCase)
                    ? import.Entry ?? method.Name : null;

        private INamedTypeSymbol? Carried(IParameterSymbol carrier)
            => Marked(carrier, Typed) is { ConstructorArguments: [{ Value: string name }] } && Qualified(name) is ( { } type, { } assembly)
                && Host.Type($"T:{type.Replace('+', '.')}") is { } found && string.Equals(found.ContainingAssembly.Name, assembly, StringComparison.Ordinal)
                    ? found : null;

        private bool Private(ITypeSymbol target, string name)
            => DocumentationCommentId.CreateDeclarationId(target.OriginalDefinition) is { } id && DocumentationCommentId.GetFirstSymbolForDeclarationId(id, Host.Whole) is ITypeSymbol held
            && Bases(held).SelectMany(owner => owner.GetMembers(name)).Any(static member => member.DeclaredAccessibility is not Accessibility.Public);

        private static ISymbol? Pointer(ITypeSymbol target, string name, RhinoSdk sdk)
            => Bases(target).SelectMany(owner => sdk.Pointers.TryGetValue(owner.OriginalDefinition, out ImmutableArray<ISymbol> found) ? found : [])
                .OfType<IMethodSymbol>().Where(static member => member is { Parameters.Length: 1 } && member.Name.Contains("Pointer"))
                .OrderBy(member => Constness(member.Name) == Constness(name) ? 0 : 1).FirstOrDefault();

        private static ISymbol? Public(ITypeSymbol target, string name, ITypeSymbol result, bool statics)
            => result.SpecialType is SpecialType.System_Void ? null
                : Bases(target).TakeWhile(static owner => owner.SpecialType is not SpecialType.System_Object).SelectMany(static owner => owner.GetMembers())
                    .Where(member => member.DeclaredAccessibility is Accessibility.Public && member.IsStatic == statics
                        && string.Equals(Stem(member.Name), Stem(name), StringComparison.OrdinalIgnoreCase) && SymbolEqualityComparer.Default.Equals(Yielded(member), result))
                    .Take(2).ToImmutableArray() is [var only] ? only : null;

        private static string Stem(string name) => string.Concat(name.Split('_').SkipWhile(static part => part is "" or "m" or "s" or "g" or "get"));

        private static ITypeSymbol? Yielded(ISymbol member)
            => member switch {
                IPropertySymbol { Parameters.IsEmpty: true, GetMethod: not null } property => property.Type,
                IFieldSymbol field => field.Type,
                IMethodSymbol { MethodKind: MethodKind.Ordinary, Parameters.IsEmpty: true, IsGenericMethod: false } method => method.ReturnType,
                _ => null,
            };

        private static int Constness(string name) => name.Contains("NonConst") ? 2 : name.Contains("Const") ? 1 : 0;

        private static bool Kind(object? kind, ImmutableArray<ISymbol> fields) => fields.OfType<IFieldSymbol>().Any(field => Equals(field.ConstantValue, kind));

        private static (string? Type, string? Assembly) Qualified(string? name)
            => name?.Split([','], 3) is [var type, var assembly, ..] ? (type.Trim(), assembly.Trim()) : default;
    }
}
