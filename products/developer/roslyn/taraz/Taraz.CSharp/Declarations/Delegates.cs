using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Declarations;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FuncEquivalentDelegateRule() : CompilationStartAnalyzer(Descriptors.FuncEquivalentDelegate) {
    private sealed class MarshaledTypes(CompilationStart host) : ScopeAnalyzer<(ITypeSymbol Type, bool Marshaled), CompilationAnalysisContext> {
        private readonly INamedTypeSymbol _object = host.Compilation.GetSpecialType(SpecialType.System_Object);

        private readonly INamedTypeSymbol? _eventArgs = host.Type(typeof(EventArgs));

        private readonly INamedTypeSymbol? _libraryImport = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");

        private readonly INamedTypeSymbol? _generatedInterface = host.Type("T:System.Runtime.InteropServices.Marshalling.GeneratedComInterfaceAttribute");

        private readonly ImmutableArray<ISymbol> _functionPointerCalls = host.Members(
            "O:System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate", "O:System.Runtime.InteropServices.Marshal.GetDelegateForFunctionPointer");

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation];

        internal override ImmutableArray<SymbolKind> SymbolKinds => [SymbolKind.NamedType, SymbolKind.Method];

        protected override IEnumerable<(ITypeSymbol Type, bool Marshaled)> Facts(ISymbol symbol, SymbolAnalysisContext analysis)
            => symbol switch {
                INamedTypeSymbol { TypeKind: TypeKind.Delegate } type when !analysis.IsGeneratedCode && RestatesFunc(type) => [(type, false)],
                IMethodSymbol { ContainingType: { } owner } method when method.IsExtern || owner.IsComImport
                    || (FindAttribute(method, _libraryImport) ?? FindAttribute(owner, _generatedInterface)) is not null => SignatureTypes(method).Select(static part => (part, true)),
                _ => [],
            };

        protected override IEnumerable<(ITypeSymbol Type, bool Marshaled)> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation { TargetMethod: var method, Arguments: var arguments } && IsOneOf(method, _functionPointerCalls)
                ? method.TypeArguments.Concat(arguments.Select(static argument => SkipConversions(argument.Value) switch {
                    ITypeOfOperation { TypeOperand: var type } => type,
                    var value => value.Type,
                }).OfType<ITypeSymbol>()).Select(static part => (part, true))
                : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<(ITypeSymbol Type, bool Marshaled)> facts, CompilationAnalysisContext end) {
            ImmutableHashSet<ISymbol> marshaled = [
                with(DeclarationComparer.s_shared),
                .. TypeComponent.From(facts.Where(static fact => fact.Marshaled).Select(static fact => fact.Type), Components).Select(static item => item.Type),
            ];
            return from fact in facts
                   where !fact.Marshaled && !marshaled.Contains(fact.Type)
                   select Diagnostic.Create(Descriptors.FuncEquivalentDelegate, fact.Type.Locations.FirstOrDefault(), fact.Type.Name);
        }

        private static IEnumerable<TypeComponent> Components(TypeComponent item)
            => item.Type switch {
                IArrayTypeSymbol array => [new(array.ElementType)],
                IPointerTypeSymbol pointer => [new(pointer.PointedAtType)],
                IFunctionPointerTypeSymbol pointer => SignatureTypes(pointer.Signature).Select(static type => new TypeComponent(type)),
                INamedTypeSymbol { DelegateInvokeMethod: { } invoke } => SignatureTypes(invoke).Select(static type => new TypeComponent(type)),
                INamedTypeSymbol named when IsInSource(named) => BaseTypesAndSelf(named).Where(IsInSource).SelectMany(TypeComponent.Fields),
                INamedTypeSymbol named => named.TypeArguments.Select(static type => new TypeComponent(type)),
                _ => [],
            };

        private bool RestatesFunc(INamedTypeSymbol type)
            => type.DelegateInvokeMethod is { ReturnsByRef: false, ReturnsByRefReadonly: false } invoke && type.GetAttributes().IsEmpty
            && type.TypeParameters.All(static parameter => !parameter.HasReferenceTypeConstraint && !parameter.HasValueTypeConstraint
                && !parameter.HasUnmanagedTypeConstraint && !parameter.HasNotNullConstraint && !parameter.HasConstructorConstraint && parameter.ConstraintTypes.IsEmpty)
            && invoke.GetReturnTypeAttributes().IsEmpty
            && invoke.Parameters.All(static parameter
                => parameter is { RefKind: RefKind.None, IsParams: false, IsOptional: false, HasExplicitDefaultValue: false, ScopedKind: ScopedKind.None }
                && parameter.GetAttributes().IsEmpty)
            && !(invoke is { ReturnsVoid: true, Parameters: [var sender, var data] } && IsSame(sender.Type, _object) && _eventArgs is not null && InheritsFrom(data.Type, _eventArgs))
            && _object.ContainingNamespace.GetTypeMembers(
                invoke.ReturnsVoid ? nameof(Action) : nameof(Func<>), invoke.Parameters.Length + (invoke.ReturnsVoid ? 0 : 1)) is [var generic]
            && SignatureTypes(invoke).Zip(generic.TypeParameters, static (argument, parameter)
                => argument is not (IPointerTypeSymbol or IFunctionPointerTypeSymbol or IErrorTypeSymbol)
                    && argument.SpecialType is not (SpecialType.System_TypedReference or SpecialType.System_ArgIterator or SpecialType.System_RuntimeArgumentHandle)
                    && (parameter.AllowsRefLikeType || (!argument.IsRefLikeType && argument is not ITypeParameterSymbol { AllowsRefLikeType: true }))).All(static accepted => accepted);

        private static IEnumerable<ITypeSymbol> SignatureTypes(IMethodSymbol method) => method.Parameters.Select(static parameter => parameter.Type).Append(method.ReturnType);
    }

    internal override GeneratedCodeAnalysisFlags GeneratedCodeAnalysis => GeneratedCodeAnalysisFlags.Analyze;

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new MarshaledTypes(host))];
}
