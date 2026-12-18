using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LocationBeforeTwoPointRule() : CompilationStartAnalyzer(Descriptors.LocationBeforeTwoPoint) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));

        bool DiscardsLocation(IInvocationOperation projection, IOperation camera, DataFlow flow) {
            bool MovesCamera(IOperation step)
                => step is IInvocationOperation { TargetMethod: var method, Instance: { } moved } && IsOneOf(method, sdk.CameraLocations)
                && flow.SameOrigin(camera, moved, property => IsOneOf(property, sdk.MainViewport));

            return flow.Before(projection, MovesCamera) is ( { IsEmpty: false }, false) && flow.Exits(projection, MovesCamera);
        }

        return [
            new AnalyzerAction.MemberReference(sdk.TwoPointProjections, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } camera } projection
                    && DiscardsLocation(projection, camera, host.Flow(projection, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, projection.Syntax.GetLocation(), camera.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaleComponentIndexRule() : CompilationStartAnalyzer(Descriptors.StaleComponentIndex) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ImmutableArray<ISymbol> shapes = host.Members("T:Rhino.Geometry.Brep", "T:Rhino.Geometry.Mesh");

        IOperation? CollectionOwner(IOperation collection, DataFlow flow)
            => flow.ReachingDefinitions(collection) switch {
                [IPropertyReferenceOperation { Property.IsIndexer: false, Instance: { } shape } list] when !IsOneOf(list.Type, shapes) && IsOneOf(shape.Type, shapes) => shape,
                [var table] => table,
                _ => null,
            };

        static IOperation? IndexedCollection(IOperation index, DataFlow flow)
            => index switch {
                IInvocationOperation { Instance: { } table } => table,
                IPropertyReferenceOperation { Instance: { } component } => flow.ReachingDefinitions(component) switch {
                    [IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list }] => list,
                    [IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var list } }] => list,
                    _ => null,
                },
                _ => null,
            };

        bool RemovesHigherIndex(IInvocationOperation removal, IOperation index, DataFlow flow) {
            bool IsIndex(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == index.Syntax;
            bool IsRemoved(IOperation value)
                => Argument(removal, 0) is { } removed && IsSameValue(SkipConversions(value), SkipConversions(removed))
                && flow.Definitions(SkipConversions(value)).SequenceEqual(flow.Definitions(SkipConversions(removed)));

            return IsOneOf(removal.TargetMethod, sdk.Removals) && Argument(removal, 0) is { } position
                && ((flow.ReachingDefinitions(position) is [IBinaryOperation {
                    OperatorMethod: null, OperatorKind: BinaryOperatorKind.Add, LeftOperand: var start, RightOperand.ConstantValue: { HasValue: true, Value: int and > 0 },
                }] && IsIndex(start))
                    || flow.Guarded(removal, (condition, outcome) => SkipConversions(condition) is IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right } test
                        && (test.OperatorKind, outcome) switch {
                            (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => IsRemoved(left) && IsIndex(right),
                            (BinaryOperatorKind.LessThan, true) or (BinaryOperatorKind.GreaterThanOrEqual, false) => IsIndex(left) && IsRemoved(right),
                            _ => false,
                        }));
        }

        bool Renumbers(IInvocationOperation edit, IOperation index, ImmutableArray<object> owner, IOperation use, DataFlow flow)
            => TargetSymbol(index) is { } member && sdk.RenumberingEdits[OriginalDeclaration(member)].Any(renumbering => IsSame(renumbering, edit.TargetMethod))
            && !(IsOneOf(edit.TargetMethod, sdk.OptionalCompactions)
                && Argument(edit, edit.TargetMethod.Parameters.Length - 1) is { ConstantValue: { HasValue: true, Value: false } })
            && edit.Instance is { } receiver && CollectionOwner(receiver, flow) is { } edited && DataFlow.SameIdentity(owner, flow.Identity(edited))
            && !RemovesHigherIndex(edit, index, flow)
            && flow.Reaches(index, edit, static _ => false) && flow.Reaches(edit, use, step => step.Syntax == index.Syntax)
            && !flow.Guarded(use, (condition, outcome) => !outcome && flow.ReachingDefinitions(condition).Any(origin => origin.Syntax == edit.Syntax));

        IEnumerable<Diagnostic> StaleUses(IOperation index, IOperation collection, ImmutableArray<object> owner, DataFlow flow)
            => from value in flow.Copies(index)
               where flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == index.Syntax
               from use in ExplicitParent(value) is IArgumentOperation { Parent: IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list } subscript }
                   && DataFlow.SameIdentity(flow.Identity(collection), flow.Identity(list))
                   ? new[] { (Subscript: subscript, Owner: CollectionOwner(list, flow) ?? list) } : []
               from edit in flow.Before(use.Subscript, step => step is IInvocationOperation change && Renumbers(change, index, owner, use.Subscript, flow))
                   .Nearest.OfType<IInvocationOperation>().Take(1)
               select Diagnostic.Create(Descriptors.StaleComponentIndex, value.Syntax.GetLocation(), value.Syntax, DisplayName(edit.TargetMethod), use.Owner.Syntax);

        return sdk.RenumberingEdits.Count is 0 ? [] : [
            new AnalyzerAction.MemberReference([.. sdk.RenumberingEdits.Select(static row => row.Key)], (index, analysis)
                => (index is IPropertyReferenceOperation || (index is IInvocationOperation call && !IsResultDiscarded(call)))
                    && host.Flow(index, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && IndexedCollection(index, flow) is { } collection && CollectionOwner(collection, flow) is { } owner && flow.Identity(owner) is { IsEmpty: false } identity
                    ? StaleUses(index, collection, identity, flow)
                    : []),
        ];
    }
}
