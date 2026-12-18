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
        if (host.Table(static host => new RhinoCommonSymbols(host)).PlugIn is not { } plugIn) return [];

        bool PlugIn(ITypeSymbol? made)
            => made is not null && TraverseBreadthFirst<ITypeSymbol>([made], static held
                => held is ITypeParameterSymbol parameter ? parameter.ConstraintTypes : [], SymbolEqualityComparer.Default)
                .Any(held => InheritsFrom(held, plugIn));

        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation, OperationKind.TypeParameterObjectCreation], (found, analysis) => {
                if (PlugIn(found.Type))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ConstructedPlugIn, found.Syntax.GetLocation(), found.Syntax));
            }),
            new AnalyzerAction.MemberReference(host.Members($"O:{typeof(Activator).FullName}.{nameof(Activator.CreateInstance)}"), (found, analysis) => {
                if (found is IInvocationOperation call
                    && ((call.TargetMethod.TypeArguments is [var generic] && PlugIn(generic))
                        || (Argument(call, 0) is { } given && (SkipConversions(given) is ITypeOfOperation stated
                            ? PlugIn(stated.TypeOperand)
                            : host.Flow(given, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(given) is
                                [ITypeOfOperation { TypeOperand: var resolved }] && PlugIn(resolved)))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ConstructedPlugIn, found.Syntax.GetLocation(), found.Syntax));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnusableRegistrationRule() : CompilationStartAnalyzer(Descriptors.UnusableRegistration) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        ImmutableArray<ISymbol> panels = host.Members("O:Rhino.UI.Panels.RegisterPanel");
        ImmutableArray<ISymbol> providers =
            host.Members("M:Rhino.Render.CustomRenderMeshes.RenderMeshProvider.RegisterProvider(Rhino.Render.CustomRenderMeshes.RenderMeshProvider,Rhino.PlugIns.PlugIn)");
        ImmutableArray<ISymbol> load = host.Members("M:Rhino.PlugIns.PlugIn.OnLoad(System.String@)");
        ImmutableArray<ISymbol> success = host.Members("F:Rhino.PlugIns.LoadReturnCode.Success");
        ImmutableArray<ISymbol> disposal = host.Members("M:Rhino.Render.CustomRenderMeshes.RenderMeshProvider.Dispose", "M:System.IDisposable.Dispose");
        ImmutableArray<ISymbol> enabled = host.Members("P:Rhino.Display.DisplayConduit.Enabled");
        ImmutableArray<ISymbol> description = host.Members("M:Rhino.DocObjects.RhinoObject.ShortDescription(System.Boolean)");
        ImmutableArray<INamedTypeSymbol> customs = [
            .. host.Members(
                "T:Rhino.DocObjects.Custom.CustomBrepObject", "T:Rhino.DocObjects.Custom.CustomCurveObject", "T:Rhino.DocObjects.Custom.CustomMeshObject",
                "T:Rhino.DocObjects.Custom.CustomPointObject").OfType<INamedTypeSymbol>(),
        ];
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        INamedTypeSymbol? identified = host.Type(typeof(GuidAttribute));

        string? Refusal(INamedTypeSymbol panel)
            => panel switch { { ContainingType: not null } or { DeclaredAccessibility: not Accessibility.Public } => "is not a public top-level type",
                { IsAbstract: true } => "is abstract",
                { IsUnboundGenericType: true } => "has unbound type parameters",
                _ when !panel.InstanceConstructors.Any(made => made.DeclaredAccessibility is Accessibility.Public && made.Parameters switch {
                    [] => true,
                    [{ RefKind: RefKind.None, Type: var only }] => IsSame(only, sdk.Document) || only.SpecialType is SpecialType.System_UInt32,
                    [{ RefKind: RefKind.None, Type: var identity }, { RefKind: RefKind.None, Type: var document }] => IsSame(identity, guid) && IsSame(document, sdk.Document),
                    _ => false,
                }) => "has no public constructor taking a `Guid` and a `RhinoDoc`, a `RhinoDoc`, a `uint`, or nothing",
                _ when identified is not null && FindAttribute(panel, identified) is null => "has no `GuidAttribute`",
                _ => null,
            };

        return [
            new AnalyzerAction.MemberReference(panels, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 1) is { } value)
                    foreach (ITypeOfOperation given in SkipConversions(value) is ITypeOfOperation stated ? [stated]
                        : host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).OfType<ITypeOfOperation>())
                        if (given.TypeOperand is INamedTypeSymbol panel && Refusal(panel) is { } reason)
                            analysis.ReportDiagnostic(Diagnostic.Create(
                                Descriptors.UnusableRegistration, value.Syntax.GetLocation(),
                                    DisplayName(call.TargetMethod), panel.Name, reason, "rejects or cannot create the panel"));
            }),
            new AnalyzerAction.MemberReference(providers, (found, analysis) => {
                if (found is not IInvocationOperation call || Argument(call, 0) is not { } given
                    || Argument(call, 1) is not { } owner
                    || analysis.ContainingSymbol is not IMethodSymbol method || !OverridesOrImplements(method, held => IsOneOf(held, load))
                    || FirstAncestor<IOperation>(call, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is not null) return;

                DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                if (flow.ReachingDefinitions(given) is not [IObjectCreationOperation { Type: INamedTypeSymbol provider } created]
                    || flow.ReachingDefinitions(owner) is not [IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }]
                    || !IsSame(method.ContainingAssembly, provider.ContainingAssembly)
                    || !ContainingSymbols(provider).OfType<INamedTypeSymbol>().All(static type => type.DeclaredAccessibility is Accessibility.Public)
                    || !provider.InstanceConstructors.Any(static made => made is { DeclaredAccessibility: Accessibility.Public, Parameters.IsEmpty: true })) return;

                IOperation scope = ContainingBody(call);
                ILookup<bool, SyntaxNode> exits = scope.Descendants().OfType<IReturnOperation>().Where(exit => ContainingBody(exit) == scope)
                    .Select(static exit => exit.ReturnedValue).OfType<IOperation>()
                    .ToLookup(result => flow.ReachingDefinitions(result) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), success)),
                        static result => result.Syntax);
                ImmutableHashSet<SyntaxNode> refused = [.. exits[false]];
                if (exits.Contains(true)
                    && flow.Exits(call, held => refused.Contains(held.Syntax)
                        || (held is IInvocationOperation release && IsOneOf(release.TargetMethod, disposal)
                            && release.Instance is { } item && flow.ReachingDefinitions(item).Any(origin => origin.Syntax == created.Syntax))))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.UnusableRegistration, given.Syntax.GetLocation(), DisplayName(call.TargetMethod), provider.Name,
                        "also qualifies for the plug-in assembly scan after `OnLoad` succeeds", "attempts a second registration"));
            }),
            new AnalyzerAction.MemberReference(description, (found, analysis) => {
                if (found is IInvocationOperation { IsVirtual: false, Instance: IInstanceReferenceOperation } call
                    && analysis.ContainingSymbol is IMethodSymbol { ContainingType: var made } method && OverriddenMembersAndSelf(method).Any(held => IsOneOf(held, description))
                    && customs.Any(custom => InheritsFrom(made, custom))
                    && FirstAncestor<ITryOperation>(call, attempt => !attempt.Catches.IsEmpty && attempt.Body.Descendants().Contains(call)) is null
                    && !host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Guarded(call, static (_, _) => true))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnusableRegistration, call.Syntax.GetLocation(), $"{made.Name}.{method.Name}",
                        call.Syntax, "reads the document copy of the object", "cannot add it because it asks for the description first"));
            }),
            new AnalyzerAction.Operation([OperationKind.ObjectCreation], (found, analysis) => {
                if (sdk.Conduit is not { } conduit || found is not IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true , Type: INamedTypeSymbol made } creation
                    || !InheritsFrom(made, conduit) || ExplicitParent(creation) is not (IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation })
                    || !BaseTypesAndSelf(made).TakeWhile(held => !IsSame(held, conduit)).OfType<INamedTypeSymbol>().All(static type => IsInSource(type)
                        && type.InstanceConstructors.All(static constructor => constructor.IsImplicitlyDeclared)
                        && type.GetMembers().All(static member => member.IsStatic || member is not (IFieldSymbol or IPropertySymbol or IEventSymbol)))
                    || (creation.Initializer is { } initializer && initializer.Initializers.Any(step
                        => step is not ISimpleAssignmentOperation { Target: IPropertyReferenceOperation property, Value.ConstantValue.Value: false }
                        || !IsOneOf(property.Property, enabled)))) return;

                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.UnusableRegistration, creation.Syntax.GetLocation(), creation.Syntax, made.Name,
                    "is discarded without enabling it", "never draws it"));
            }),
        ];
    }
}
