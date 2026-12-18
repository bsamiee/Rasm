using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : UntestedResultAnalyzer(Descriptors.UntestedResult) {
    internal override IEnumerable<ResultFamily> Families(CompilationStart host) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        return [
            new([.. sdk.NullResults.Where(static member => Annotation(member) is not NullableAnnotation.NotAnnotated)], [null], []),
            new(sdk.EmptyResults, [Array.Empty<object>()], []),
            new(sdk.MissingIndexes, [-1d], []),
            new(sdk.Collapses, [-1d, -2d], []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedTreeEditRule() : CompilationStartAnalyzer(Descriptors.DroppedTreeEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Table(static held => new GrasshopperSymbols(held)).TreeEdits, (found, analysis) => {
                if (found is IInvocationOperation call && Discarded(call) && !call.Arguments.Any(argument => argument.Parameter?.RefKind is RefKind.Out
                    && argument.Value is not (IDiscardOperation or IDeclarationExpressionOperation { Expression: IDiscardOperation })
                    && (!Assigned(argument).Any() || host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Reads(argument).Any())))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DroppedTreeEdit,
                        Named(call), call.TargetMethod.Name, call.TargetMethod.ReturnType.ToDisplayString(s_shown)));
            }),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnitScalingResultRule() : CompilationStartAnalyzer(Descriptors.UnitScalingResult) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Table(static held => new GrasshopperSymbols(held)).UnitScales, (found, analysis) => {
                if (found is not IInvocationOperation call || call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is not { } output)
                    return;

                DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                if (flow.Copies(output).Any(read =>
                    Variable(read) is not null && flow.ReachingDefinitions(read) is { IsEmpty: false } factors && factors.All(origin => origin.Syntax == output.Syntax)
                    && (Consumer(read) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null }
                        || (Consumer(read) is ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null, Value: var value }
                            && Stripped(value) == read))
                    && flow.Guarded(read, (condition, truth) => truth && flow.ReachingDefinitions(condition) is { IsEmpty: false } tests
                        && tests.All(origin => origin.Syntax == call.Syntax))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnitScalingResult, Named(call), call.TargetMethod.Name));
            }),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LoadedPlugInIdRule() : CompilationStartAnalyzer(Descriptors.LoadedPlugInId) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        INamedTypeSymbol? fin = host.Type("T:LanguageExt.Fin`1");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ImmutableArray<ISymbol> empty = guid?.GetMembers(nameof(Guid.Empty)) ?? [];
        ImmutableArray<ISymbol> equality = guid?.GetMembers(nameof(Guid.Equals)) ?? [];

        bool Success(IOperation value) => Among(Target(Stripped(value)), sdk.PlugInSuccesses);

        bool Empty(IOperation value)
            => Stripped(value) is var held && Same(held.Type, guid)
            && (held is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true } || Among(Target(held), empty));

        bool Returned(IOperation read)
            => Consumer(Chain(read, value => Consumer(value) switch {
                IConversionOperation { IsImplicit: true, OperatorMethod.ContainingType: { } declaring } wrapped when Same(declaring, fin) => wrapped,
                IConditionalOperation { Type: not null } choice when Stripped(choice.Condition) != value => choice,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when Stripped(arm.Value) == value => expression,
                _ => null,
            }).Last()) is IReturnOperation;

        bool Compared(DataFlow flow, IOperation condition, IOperation source, Func<IOperation, bool> expected, BinaryOperatorKind relation) {
            bool From(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == source.Syntax;
            bool Pair(IOperation left, IOperation right) => (expected(left) && From(right)) || (expected(right) && From(left));
            return Stripped(condition) switch {
                IBinaryOperation comparison when comparison.OperatorKind == relation => Pair(comparison.LeftOperand, comparison.RightOperand),
                IInvocationOperation { Instance: { } instance, Arguments: [var argument] } call when relation is BinaryOperatorKind.Equals
                    && Among(call.TargetMethod, equality) => Pair(instance, argument.Value),
                IIsPatternOperation test => From(test.Value) && Matches(test.Pattern, expected, relation),
                _ => false,
            };
        }

        return sdk.PlugInSuccesses.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.PlugInLoads, (found, analysis) => {
                if (found is IInvocationOperation load && host.Flow(load, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (Diagnostic finding in
                        from output in load.Arguments
                        where output.Parameter?.RefKind is RefKind.Out
                        from read in flow.Copies(output)
                        where Variable(read) is not null && Returned(read) && flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == output.Syntax
                            && flow.Guarded(read,
                                (condition, outcome) => Compared(flow, condition, load, Success, outcome ? BinaryOperatorKind.Equals : BinaryOperatorKind.NotEquals))
                            && !flow.Guarded(read,
                                (condition, outcome) => Compared(flow, condition, output, Empty, outcome ? BinaryOperatorKind.NotEquals : BinaryOperatorKind.Equals))
                        select Diagnostic.Create(Descriptors.LoadedPlugInId, read.Syntax.GetLocation(), read.Syntax))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static bool Matches(IPatternOperation pattern, Func<IOperation, bool> expected, BinaryOperatorKind relation)
        => pattern switch {
            IConstantPatternOperation constant => relation is BinaryOperatorKind.Equals && expected(constant.Value),
            INegatedPatternOperation negated
                => Matches(negated.Pattern, expected, relation is BinaryOperatorKind.Equals ? BinaryOperatorKind.NotEquals : BinaryOperatorKind.Equals),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when relation is BinaryOperatorKind.Equals
                => Matches(either.LeftPattern, expected, relation) && Matches(either.RightPattern, expected, relation),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveCountBoundRule() : CompilationStartAnalyzer(Descriptors.ActiveCountBound) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> ranges = host.Members("O:System.Linq.Enumerable.Range");
        IEnumerable<(ISymbol? Index, IOperation Body)> Indexes(IOperation bound)
            => Consumer(bound) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.LessThan, LeftOperand: var index, RightOperand: var limit } test when Stripped(limit) == bound
                    => Ancestor<ILoopOperation>(test, loop => loop switch {
                        IForLoopOperation { Condition: { } condition } => condition.DescendantsAndSelf().Contains(test),
                        IWhileLoopOperation { Condition: { } condition } => condition.DescendantsAndSelf().Contains(test),
                        _ => false,
                    }) is { Body: var body } ? [(Variable(Stripped(index)), body)] : [],
                IArgumentOperation { Parent: IInvocationOperation range } when Among(range.TargetMethod, ranges) => Consumer(range) switch {
                    IForEachLoopOperation { LoopControlVariable: IVariableDeclaratorOperation { Symbol: var index }, Body: var body } => [(index, body)],
                    IArgumentOperation { Parent: IInvocationOperation query } => query.Arguments.SelectMany(static IEnumerable<(ISymbol? Index, IOperation Body)> (argument)
                        => Lambda(argument.Value) is { Symbol.Parameters: [var index, ..], Body: var body } ? [(index, body)] : []),
                    _ => [],
                },
                _ => [],
            };
        return [
            new AnalyzerAction.MemberReference(
                host.Members(
                    "P:Rhino.DocObjects.Tables.InstanceDefinitionTable.ActiveCount", "P:Rhino.DocObjects.Tables.LayerTable.ActiveCount",
                    "P:Rhino.DocObjects.Tables.LinetypeTable.ActiveCount", "P:Rhino.DocObjects.Tables.MarkupTable.ActiveCount",
                    "P:Rhino.DocObjects.Tables.PageViewGroupTable.ActiveCount", "P:Rhino.DocObjects.Tables.SectionStyleTable.ActiveCount"),
                (found, analysis) => {
                    if (found is IPropertyReferenceOperation { Instance: { } table, Property: var count }
                        && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                        && (from bound in flow.Copies(found)
                            from row in Indexes(bound)
                            from read in row.Body.DescendantsAndSelf().OfType<IPropertyReferenceOperation>()
                            where read is { Property.IsIndexer: true, Arguments: [{ Value: var position }], Instance: { } indexed } && Same(Variable(Stripped(position)), row.Index)
                                && (flow.SameOrigin(indexed, table, static _ => true) || OperationShape.Equivalent(Stripped(indexed), Stripped(table)))
                            select read).FirstOrDefault() is { } entry)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ActiveCountBound, found.Syntax.GetLocation(), Label(count), entry.Syntax));
                }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnpassedOptionsRule() : CompilationStartAnalyzer(Descriptors.UnpassedOptions) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? dictionary = host.Type("T:Rhino.Collections.ArchivableDictionary");
        bool Options(ITypeSymbol type)
            => InAssemblyOf(type, dictionary) && type.GetMembers().OfType<IMethodSymbol>().Any(method
                => method is { MethodKind: MethodKind.Ordinary, IsStatic: false, Parameters.IsEmpty: true } && Same(method.ReturnType, dictionary));
        return dictionary is null ? [] : [
            new AnalyzerAction.Operation([OperationKind.VariableDeclarator], (found, analysis) => {
                if (found is IVariableDeclaratorOperation { Symbol: var options, Initializer.Value: var value }
                    && Stripped(value) is IObjectCreationOperation { Type: { } type } && Options(type)
                    && References(found, options).ToImmutableArray() is { IsEmpty: false } uses
                    && uses.All(static use => use.Parent is IMemberReferenceOperation member && member.Instance == use && Written(member)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnpassedOptions, found.Syntax.GetLocation(), options.Name));
            }),
        ];
    }
}
