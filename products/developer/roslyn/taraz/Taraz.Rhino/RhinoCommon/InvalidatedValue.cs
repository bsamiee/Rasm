using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LocationBeforeTwoPointRule() : CompilationStartAnalyzer(Descriptors.LocationBeforeTwoPoint) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        bool Unrestored(DataFlow flow, IInvocationOperation projection, IOperation camera) {
            bool Locates(IOperation held)
                => held is IInvocationOperation { Instance: { } aimed } call && IsOneOf(call.TargetMethod, sdk.CameraLocations)
                && flow.SameOrigin(camera, aimed, property => IsOneOf(property, sdk.MainViewport));

            return flow.Before(projection, Locates) is ( { IsEmpty: false }, false) && flow.Exits(projection, Locates);
        }

        return [
            new AnalyzerAction.MemberReference(sdk.TwoPointProjections, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } camera } projection
                    && Unrestored(host.Flow(projection, analysis.GetControlFlowGraph(), analysis.CancellationToken), projection, camera))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, projection.Syntax.GetLocation(), camera.Syntax));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaleComponentIndexRule() : CompilationStartAnalyzer(Descriptors.StaleComponentIndex) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<INamedTypeSymbol> shapes = [.. host.Members("T:Rhino.Geometry.Brep", "T:Rhino.Geometry.Mesh").OfType<INamedTypeSymbol>()];

        IOperation? Whole(DataFlow flow, IOperation collection)
            => flow.ReachingDefinitions(collection) switch {
                [IPropertyReferenceOperation { Property.IsIndexer: false, Instance: { } shape } list] when !IsOneOf(list.Type, shapes) && IsOneOf(shape.Type, shapes) => shape,
                [var table] => table,
                _ => null,
            };

        static IOperation? Collection(DataFlow flow, IOperation index)
            => index switch {
                IInvocationOperation { Instance: { } table } => table,
                IPropertyReferenceOperation { Instance: { } component } => flow.ReachingDefinitions(component) switch {
                    [IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list }] => list,
                    [IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var list } }] => list,
                    _ => null,
                },
                _ => null,
            };

        bool Above(DataFlow flow, IInvocationOperation removal, IOperation index) {
            bool Saved(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == index.Syntax;
            return IsOneOf(removal.TargetMethod, sdk.Removals) && Argument(removal, 0) is { } removed
                && ((flow.ReachingDefinitions(removed) is [IBinaryOperation {
                    OperatorMethod: null, OperatorKind: BinaryOperatorKind.Add, LeftOperand: var start, RightOperand.ConstantValue: { HasValue: true, Value: int and > 0 },
                }] && Saved(start))
                    || flow.Guarded(removal, (condition, outcome) => SkipConversions(condition) is IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right } test
                        && (test.OperatorKind, outcome) switch {
                            (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => Removed(left) && Saved(right),
                            (BinaryOperatorKind.LessThan, true) or (BinaryOperatorKind.GreaterThanOrEqual, false) => Saved(left) && Removed(right),
                            _ => false,
                        }));

            bool Removed(IOperation value)
                => IsSameValue(SkipConversions(value), SkipConversions(removed)) && flow.Definitions(SkipConversions(value)).SequenceEqual(flow.Definitions(SkipConversions(removed)));
        }

        bool Invalidates(DataFlow flow, IOperation read, IOperation index, ImmutableArray<object> identity, IInvocationOperation edit)
            => IsOneOf(edit.TargetMethod, sdk.Renumbering[OriginalDeclaration(TargetSymbol(index)!)])
            && !(IsOneOf(edit.TargetMethod, sdk.OptionalCompactions)
                && Argument(edit, edit.TargetMethod.Parameters.Length - 1) is { ConstantValue: { HasValue: true, Value: false } })
            && edit.Instance is { } receiver && Whole(flow, receiver) is { } edited && DataFlow.SameIdentity(identity, flow.Identity(edited))
            && !Above(flow, edit, index)
            && flow.Reaches(index, edit, static _ => false) && flow.Reaches(edit, read, held => held.Syntax == index.Syntax)
            && !flow.Guarded(read, (condition, outcome) => !outcome && flow.ReachingDefinitions(condition).Any(origin => origin.Syntax == edit.Syntax));

        return sdk.Renumbering.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. sdk.Renumbering.Keys], (found, analysis) => {
                if ((found is IPropertyReferenceOperation || (found is IInvocationOperation call && !IsResultDiscarded(call)))
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Collection(flow, found) is { } collection && Whole(flow, collection) is { } whole && flow.Identity(whole) is { IsEmpty: false } identity)
                    foreach (Diagnostic finding in
                        from value in flow.Copies(found)
                        where flow.ReachingDefinitions(value) is [var held] && held.Syntax == found.Syntax
                        from read in ExplicitParent(value) is IArgumentOperation { Parent: IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list } subscript }
                            && DataFlow.SameIdentity(flow.Identity(collection), flow.Identity(list))
                            ? new[] { (Use: subscript, Owner: Whole(flow, list) ?? list) } : []
                        from edit in flow.Before(read.Use, step => step is IInvocationOperation change && Invalidates(flow, read.Use, found, identity, change))
                            .Nearest.OfType<IInvocationOperation>().Take(1)
                        select Diagnostic.Create(
                            Descriptors.StaleComponentIndex, value.Syntax.GetLocation(), value.Syntax, DisplayName(edit.TargetMethod), read.Owner.Syntax))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }
}
