using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Rhino.RhinoCommon;

namespace Taraz.Analyzers.Rhino.Grasshopper;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutatedInputRule() : CompilationStartAnalyzer(Descriptors.MutatedInput) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static held => new GrasshopperSymbols(held));
        RhinoCommonSymbols rhino = host.Table(static held => new RhinoCommonSymbols(held));
        if (grasshopper.DataAccess is null || rhino.Geometry is not { } geometry)
            return [];

        ImmutableHashSet<ISymbol> reads = grasshopper.Reads.Keys.Concat(host.Members(
            "O:Grasshopper2.Components.IDataAccess.GetItem", "O:Grasshopper2.Components.IDataAccess.GetIPears", "O:Grasshopper2.Components.IDataAccess.GetPears",
            "O:Grasshopper2.Components.IDataAccess.GetItemWithTypeAssistant", "O:Grasshopper2.Components.IDataAccess.GetItemWithCurveAssistant",
            "O:Grasshopper2.Components.IDataAccess.GetItemWithSurfaceAssistant")).Select(Declaration).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> views = host.Members([
            "O:Grasshopper2.Data.IPear.Item", "O:Grasshopper2.Data.Pear`1.Item", "P:Grasshopper2.Data.ITwig.Item(System.Int32)", "P:Grasshopper2.Data.Twig`1.Item(System.Int32)",
            "P:Grasshopper2.Data.Twig`1.Items", "P:Grasshopper2.Data.Twig`1.NonNullItems", "P:Grasshopper2.Data.Twig`1.Pears", "P:Grasshopper2.Data.Twig`1.NonNullPears",
            .. from tree in ImmutableArray.Create("ITree", "Tree`1")
               from view in ImmutableArray.Create("Twigs", "Items", "Pears", "AllTwigs", "AllItems", "NonNullItems", "AllPears", "NonNullPears")
               select $"P:Grasshopper2.Data.{tree}.{view}",
            "O:Grasshopper2.Data.ITwig.ItemAt", "O:Grasshopper2.Data.ITwig.ToPearArray", "O:Grasshopper2.Data.Twig`1.ItemAt",
            "O:Grasshopper2.Data.Twig`1.ToItemArray", "O:Grasshopper2.Data.Twig`1.ToPearArray",
        ]);
        IOperation? Forward(IOperation held)
            => held switch {
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var items } } => items,
                IArrayElementReferenceOperation { ArrayReference: var items } => items,
                IPropertyReferenceOperation { Instance: { } items, Property: var property } when Fulfilled(property).Any(member => Among(member, views)) => items,
                IInvocationOperation { Instance: { } items, TargetMethod: var method } when Fulfilled(method).Any(member => Among(member, views)) => items,
                _ => null,
            };

        void Report(IOperation operation, IOperation receiver, ISymbol edited, OperationAnalysisContext analysis) {
            IMethodSymbol? read = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver, Forward)
                .OfType<IArgumentOperation>().Where(static argument => argument.Parameter?.RefKind is RefKind.Out)
                .Select(static argument => argument.Parent).OfType<IInvocationOperation>().Select(static call => call.TargetMethod)
                .FirstOrDefault(method => Fulfilled(method).Any(member => reads.Contains(Declaration(member))));
            if (read is not null)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MutatedInput, Named(operation), edited.Name, read.Name));
        }

        return [
            new AnalyzerAction.MemberReference(rhino.GeometryEdits, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } receiver } call)
                    Report(call, receiver, call.TargetMethod, analysis);
            }),
            new AnalyzerAction.Operation([OperationKind.PropertyReference], (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                    && InAssemblyOf(property, geometry) && Derives(receiver.Type, geometry) && Written(found))
                    Report(found, receiver, property, analysis);
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MismatchedAccessRule() : CompilationStartAnalyzer(Descriptors.MismatchedAccess) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols sdk = host.Table(static held => new GrasshopperSymbols(held));
        if (sdk is not { InputAdder: { } adder, DataAccess: { } data, Fits.IsEmpty: false } || sdk.InputDeclarations.IsEmpty)
            return [];

        ImmutableDictionary<object, IFieldSymbol> modes = sdk.Fits.Keys.OfType<IFieldSymbol>()
            .SelectMany(static mode => mode.ConstantValue is { } value ? new[] { (Value: value, Mode: mode) } : [])
            .ToImmutableDictionary(static row => row.Value, static row => row.Mode);
        INamedTypeSymbol? accessType = modes.Values.FirstOrDefault()?.ContainingType;
        ImmutableHashSet<ISymbol> additions = adder.GetMembers().OfType<IMethodSymbol>()
            .Where(static member => member.MethodKind is MethodKind.Ordinary && !member.IsStatic)
            .ToImmutableHashSet<ISymbol>(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> topological = host.Members("M:Grasshopper2.Components.InputAdder.AddTopological(System.String,System.String,System.String)");
        IFieldSymbol? tree = host.Members("F:Grasshopper2.Parameters.Access.Tree").OfType<IFieldSymbol>().FirstOrDefault();
        ImmutableArray<ISymbol> settings = host.Members(
            "O:Grasshopper2.Parameters.Parameter`1.Set", "P:Grasshopper2.Parameters.Parameter`1.Presets",
            "O:Grasshopper2.Parameters.Presets`1.Add", "O:Grasshopper2.Parameters.Presets`1.AddEnum", "O:Grasshopper2.Parameters.Presets`1.AddEnumByType",
            "O:Grasshopper2.Parameters.Presets`1.Clear", "O:Grasshopper2.Parameters.Presets`1.TryCopyFrom");
        ConcurrentDictionary<INamedTypeSymbol, ImmutableList<IFieldSymbol?>> layouts = new(SymbolEqualityComparer.Default);

        ImmutableList<IFieldSymbol?> Inputs(INamedTypeSymbol owner, OperationAnalysisContext analysis) {
            if (Bases(owner).SelectMany(type => sdk.InputDeclarations.Select(declaration
                => declaration.Name).Distinct(StringComparer.Ordinal).SelectMany(name => type.GetMembers(name)))
                    .OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Among(held, sdk.InputDeclarations))) is not { } method
                || method.DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(analysis.CancellationToken) is not { } syntax
                || host.Operation(syntax, analysis.CancellationToken) is not IMethodBodyOperation { Parent: null } body)
                return [];

            DataFlow flow = host.Flow(body, ControlFlowGraph.Create(body, analysis.CancellationToken), analysis.CancellationToken);
            return Walk(body.BlockBody ?? body.ExpressionBody) ?? [];

            ImmutableList<IFieldSymbol?>? Walk(IOperation? step)
                => step switch {
                    null or IReturnOperation { ReturnedValue: null, IsImplicit: true } => [],
                    IConditionalOperation { Condition.ConstantValue: { HasValue: true, Value: bool chosen } } choice => Walk(chosen ? choice.WhenTrue : choice.WhenFalse),
                    IConditionalOperation { Condition: var test, WhenTrue: var chosen, WhenFalse: var other } when Pure(test)
                        => (Walk(chosen), Walk(other)) switch {
                            ( { } left, { } right) when left.Count == right.Count => [.. left.Zip(right, static (one, two) => Same(one, two) ? one : null)],
                            _ => null,
                        },
                    IInvocationOperation call when additions.Contains(Declaration(call.TargetMethod))
                        && call.Instance is { } receiver && flow.ReachingDefinitions(receiver) is { IsEmpty: false } values
                        && values.All(value => Same(Variable(value), method.Parameters[0]))
                        => Children(call)?.Add(Among(call.TargetMethod, topological) ? tree : Access(call.Arguments)),
                    IObjectCreationOperation { Constructor: { } made } creation when InAssemblyOf(made, adder) => Children(creation),
                    var configured when Among(Target(configured), settings) => Children(configured),
                    IBlockOperation or IExpressionStatementOperation or IVariableDeclarationGroupOperation or IVariableDeclarationOperation
                        or IVariableDeclaratorOperation or IVariableInitializerOperation or IArgumentOperation or IArrayCreationOperation
                        or IArrayInitializerOperation or IConversionOperation { IsImplicit: true, OperatorMethod: null }
                        or ISimpleAssignmentOperation { Target: IDiscardOperation } => Children(step),
                    IDiscardOperation => [],
                    var pure when Pure(pure) => [],
                    _ => null,
                };

            ImmutableList<IFieldSymbol?>? Children(IOperation step)
                => step.ChildOperations.Aggregate<IOperation, ImmutableList<IFieldSymbol?>?>([],
                    (before, child) => before is not null && Walk(child) is { } added ? before.AddRange(added) : null);

            IFieldSymbol? Access(ImmutableArray<IArgumentOperation> arguments)
                => arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, accessType))?.Value.ConstantValue
                    is { HasValue: true, Value: { } value } && modes.TryGetValue(value, out IFieldSymbol? access) ? access : null;
        }

        return [new AnalyzerAction.MemberReference([.. sdk.Reads.Keys], (found, analysis) => {
            if (found is not IInvocationOperation { Instance: { } receiver } call || Argument(call, 0) is not { ConstantValue: { HasValue: true, Value: int index } }
                || analysis.ContainingSymbol is not IMethodSymbol method || !Overridden(method).Any(held => Among(held, sdk.Processes))
                || method.Parameters.FirstOrDefault(parameter => Same(parameter.Type, data)) is not { } input
                || Fulfilled(call.TargetMethod).Select(Declaration).FirstOrDefault(sdk.Reads.ContainsKey) is not { } read)
                return;

            ISymbol wanted = sdk.Reads[read];
            ImmutableList<IFieldSymbol?> declared = layouts.GetOrAdd(method.ContainingType, made => Inputs(made, analysis));
            if (index >= 0 && index < declared.Count && declared[index] is { } access && !Same(access, wanted) && sdk.Fits.TryGetValue(access, out ISymbol? fitted)
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver) is { IsEmpty: false } origins
                && origins.All(origin => Same(Variable(origin), input)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MismatchedAccess, Named(call), call.TargetMethod.Name, index, access.Name, fitted.Name));
        })];
    }
}
