using System.Collections.Immutable;
using System.Runtime.InteropServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ConstructedPlugInRule() : CompilationStartAnalyzer(Descriptors.ConstructedPlugIn) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.PlugIn is not { } plugIn) return [];

        INamedTypeSymbol? systemType = host.Type(typeof(Type));
        ImmutableArray<ISymbol> activators = [
            .. host.Members($"O:{typeof(Activator).FullName}.{nameof(Activator.CreateInstance)}").OfType<IMethodSymbol>()
                .Where(method => method.TypeParameters.Length is 1 || (method.Parameters is [{ Type: var first }, ..] && IsSame(first, systemType))),
        ];

        bool IsPlugIn(ITypeSymbol? type)
            => type is not null && TraverseBreadthFirst<ITypeSymbol>([type], static constrained
                => constrained is ITypeParameterSymbol parameter ? parameter.ConstraintTypes : [], SymbolEqualityComparer.Default)
                .Any(constraint => InheritsFrom(constraint, plugIn));

        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation, OperationKind.TypeParameterObjectCreation], (creation, _)
                => IsPlugIn(creation.Type) ? [Diagnostic.Create(Descriptors.ConstructedPlugIn, creation.Syntax.GetLocation(), creation.Syntax)] : []),
            new AnalyzerAction.MemberReference(activators, (operation, analysis)
                => operation is IInvocationOperation call
                    && ((call.TargetMethod.TypeArguments is [var argument] && IsPlugIn(argument))
                        || (Argument(call, 0) is { } value && (SkipConversions(value) is ITypeOfOperation direct
                            ? IsPlugIn(direct.TypeOperand)
                            : host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value) is { IsEmpty: false } origins
                                && origins.All(origin => origin is ITypeOfOperation { TypeOperand: var type } && IsPlugIn(type)))))
                    ? [Diagnostic.Create(Descriptors.ConstructedPlugIn, call.Syntax.GetLocation(), call.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnusableRegistrationRule() : CompilationStartAnalyzer(Descriptors.UnusableRegistration) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Document is null && sdk.Conduit is null) return [];

        ImmutableArray<ISymbol> load = host.Members("M:Rhino.PlugIns.PlugIn.OnLoad(System.String@)");
        ImmutableArray<ISymbol> successes = host.Members("F:Rhino.PlugIns.LoadReturnCode.Success");
        ImmutableArray<ISymbol> disposals = [.. sdk.Disposals, .. host.Members("M:Rhino.Render.CustomRenderMeshes.RenderMeshProvider.Dispose")];
        ImmutableArray<ISymbol> enabled = host.Members("P:Rhino.Display.DisplayConduit.Enabled");
        ImmutableArray<ISymbol> descriptions = host.Members("M:Rhino.DocObjects.RhinoObject.ShortDescription(System.Boolean)");
        ImmutableArray<ISymbol> customObjects = host.Members(
            "T:Rhino.DocObjects.Custom.CustomBrepObject", "T:Rhino.DocObjects.Custom.CustomCurveObject", "T:Rhino.DocObjects.Custom.CustomMeshObject",
            "T:Rhino.DocObjects.Custom.CustomPointObject");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        INamedTypeSymbol? identifier = host.Type(typeof(GuidAttribute));

        bool IsPanelConstructor(IMethodSymbol constructor)
            => constructor.DeclaredAccessibility is Accessibility.Public && constructor.Parameters switch {
                [] => true,
                [{ RefKind: RefKind.None, Type: var document }] => IsSame(document, sdk.Document) || document.SpecialType is SpecialType.System_UInt32,
                [{ RefKind: RefKind.None, Type: var id }, { RefKind: RefKind.None, Type: var document }] => IsSame(id, guid) && IsSame(document, sdk.Document),
                _ => false,
            };

        string? PanelDefect(INamedTypeSymbol panel)
            => panel switch {
                _ when panel.ContainingType is not null || panel.DeclaredAccessibility is not Accessibility.Public => "is not a public top-level type",
                { IsStatic: true } => "is static",
                { IsAbstract: true } => "is abstract",
                { IsValueType: true } => "is a value type",
                { IsUnboundGenericType: true } => "has unbound type parameters",
                _ when !panel.InstanceConstructors.Any(IsPanelConstructor) => "has no public constructor taking a `Guid` and a `RhinoDoc`, a `RhinoDoc`, a `uint`, or nothing",
                _ when identifier is not null && FindAttribute(panel, identifier) is null => "has no `GuidAttribute`",
                _ => null,
            };

        static bool IsFoundByScan(INamedTypeSymbol provider)
            => ContainingSymbols(provider).OfType<INamedTypeSymbol>().All(static type => type.DeclaredAccessibility is Accessibility.Public && !type.IsGenericType)
            && provider.InstanceConstructors.Any(static constructor => constructor is { DeclaredAccessibility: Accessibility.Public, Parameters.IsEmpty: true });

        bool StaysRegistered(IInvocationOperation registration, IOperation provider, DataFlow flow) {
            ILookup<bool, SyntaxNode> returns = ContainingBody(registration)
                .Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IReturnOperation>()
                .Select(static exit => exit.ReturnedValue).OfType<IOperation>()
                .ToLookup(result => flow.ReachingDefinitions(result) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), successes)),
                    static result => result.Syntax);
            return returns.Contains(true) && flow.Exits(registration, step => returns[false].Contains(step.Syntax)
                || (step is IInvocationOperation { TargetMethod: var method, Instance: { } disposed } && IsOneOf(method, disposals)
                    && flow.ReachingDefinitions(disposed).Any(origin => origin.Syntax == provider.Syntax)));
        }

        bool HasNoState(INamedTypeSymbol conduit)
            => BaseTypesAndSelf(conduit).TakeWhile(type => !IsSame(type, sdk.Conduit)).OfType<INamedTypeSymbol>().All(static type => IsInSource(type)
                && type.InstanceConstructors.All(static constructor => constructor.IsImplicitlyDeclared)
                && type.GetMembers().All(static member => member.IsStatic || member is not (IFieldSymbol or IPropertySymbol or IEventSymbol)));

        return [
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.UI.Panels.RegisterPanel", "O:Rhino.UI.PanelSystem.Register"), (operation, analysis)
                => operation is IInvocationOperation call && Argument(call, 1) is { } value
                    ? (SkipConversions(value) is ITypeOfOperation direct
                            ? [direct]
                            : host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).OfType<ITypeOfOperation>())
                        .Select(static type => type.TypeOperand).OfType<INamedTypeSymbol>().Distinct<INamedTypeSymbol>(SymbolEqualityComparer.Default)
                        .Select(panel => PanelDefect(panel) is { } defect
                            ? Diagnostic.Create(Descriptors.UnusableRegistration, value.Syntax.GetLocation(),
                                DisplayName(call.TargetMethod), panel.Name, defect, "rejects or cannot create the panel")
                            : null).OfType<Diagnostic>()
                    : []),
            new AnalyzerAction.MemberReference(
                host.Members("M:Rhino.Render.CustomRenderMeshes.RenderMeshProvider.RegisterProvider(Rhino.Render.CustomRenderMeshes.RenderMeshProvider,Rhino.PlugIns.PlugIn)"),
                (operation, analysis) => operation is IInvocationOperation call && Argument(call, 0) is { } value && Argument(call, 1) is { } owner
                    && analysis.ContainingSymbol is IMethodSymbol method && OverridesOrImplements(method, member => IsOneOf(member, load)) && CallGraph.EnclosingFunction(call) is null
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(value) is [IObjectCreationOperation { Type: INamedTypeSymbol provider } creation]
                    && flow.ReachingDefinitions(owner) is [IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }]
                    && IsSame(method.ContainingAssembly, provider.ContainingAssembly) && IsFoundByScan(provider) && StaysRegistered(call, creation, flow)
                        ? [Diagnostic.Create(Descriptors.UnusableRegistration, value.Syntax.GetLocation(), DisplayName(call.TargetMethod), provider.Name,
                            "also qualifies for the plug-in assembly scan after `OnLoad` succeeds", "attempts a second registration")]
                        : []),
            new AnalyzerAction.MemberReference(descriptions, (operation, analysis)
                => operation is IInvocationOperation { IsVirtual: false, Instance: IInstanceReferenceOperation } call
                    && analysis.ContainingSymbol is IMethodSymbol { ContainingType: var type } method
                    && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, descriptions)) && BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, customObjects))
                    && !RhinoCommonSymbols.IsCaught(call)
                    ? [Diagnostic.Create(Descriptors.UnusableRegistration, call.Syntax.GetLocation(), $"{type.Name}.{method.Name}",
                        call.Syntax, "reads the document copy of the object", "cannot add it because it asks for the description first")]
                    : []),
            .. sdk.Conduit is not null
                ? [new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, _)
                    => operation is IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true, Type: INamedTypeSymbol type, Initializer: var initializer } creation
                        && InheritsFrom(type, sdk.Conduit)
                        && ExplicitParent(creation) is IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }
                        && HasNoState(type) && initializer?.Initializers.Any(step
                            => step is not ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property }, Value.ConstantValue.Value: false }
                            || !IsOneOf(property, enabled)) is not true
                        ? [Diagnostic.Create(Descriptors.UnusableRegistration, creation.Syntax.GetLocation(), creation.Syntax, type.Name,
                            "is discarded without enabling it", "never draws it")]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
        ];
    }
}
