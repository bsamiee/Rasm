using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncheckedKeyReadRule() : CompilationStartAnalyzer(Descriptors.UncheckedKeyRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? settings = host.Type("T:Rhino.PersistentSettings");
        INamedTypeSymbol? archive = host.Type("T:Rhino.Collections.ArchivableDictionary");
        ISymbol? child = host.Members("M:Rhino.PersistentSettings.GetChild(System.String)").SingleOrDefault();
        ISymbol? implicitEnum = host.Members("M:Rhino.Collections.ArchivableDictionary.GetEnumValue``1").SingleOrDefault();
        INamedTypeSymbol? missing = host.Type(typeof(KeyNotFoundException));
        ImmutableArray<ISymbol> projections = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}");
        ImmutableArray<ISymbol> contains = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Contains)}", "M:System.Collections.Generic.ICollection`1.Contains(`0)");
        ImmutableArray<ISymbol> dropped = host.Members("M:Rhino.PersistentSettings.DeleteChild(System.String)");
        ImmutableArray<ISymbol> deleted = host.Members(
            "M:Rhino.PersistentSettings.DeleteItem(System.String)", "M:Rhino.Collections.ArchivableDictionary.Remove(System.String)",
            "O:Rhino.Collections.ArchivableDictionary.RemoveEnumValue", "M:Rhino.Collections.ArchivableDictionary.Clear");
        ImmutableDictionary<ISymbol, (IMethodSymbol Attempt, ImmutableArray<ISymbol> Tests, ImmutableArray<ISymbol> Removals, IPropertySymbol? Keys)> contracts = (
            from owner in new[] { settings, archive }.OfType<INamedTypeSymbol>()
            let methods = owner.GetMembers().OfType<IMethodSymbol>().Where(static method => method is { IsStatic: false, DeclaredAccessibility: Accessibility.Public })
                .ToLookup(static method => method.Name, StringComparer.Ordinal)
            let values = owner.GetMembers("Keys").OfType<IPropertySymbol>().SingleOrDefault()
            let children = owner.GetMembers("ChildKeys").OfType<IPropertySymbol>().SingleOrDefault()
            let childTest = methods["TryGetChild"].SingleOrDefault()
            let tests = methods["ContainsKey"].Cast<ISymbol>().Concat(from attempt in methods.SelectMany(static named => named)
                                                                      where attempt is {
                                                                          ReturnType.SpecialType: SpecialType.System_Boolean,
                                                                          Parameters: [{ Type.SpecialType: SpecialType.System_String }, { RefKind: RefKind.Out }],
                                                                      }
                                                                          && attempt.Name.StartsWith("TryGet", StringComparison.Ordinal) && !IsSame(attempt, childTest)
                                                                      select attempt).ToImmutableArray()
            from getter in methods.SelectMany(static row => row)
            let read = AssociatedMember(getter)
            let implicitKey = IsSame(read, implicitEnum)
            let attemptName = getter.AssociatedSymbol is IPropertySymbol { IsIndexer: true } && getter.MethodKind is MethodKind.PropertyGet ? "TryGetValue"
                : getter.MethodKind is MethodKind.Ordinary && getter.Name.StartsWith("Get", StringComparison.Ordinal) ? $"Try{getter.Name}" : null
            where attemptName is not null
            from attempt in methods[attemptName]
            where attempt.Arity == getter.Arity && attempt.ReturnType.SpecialType is SpecialType.System_Boolean
            let inputs = implicitKey ? 1 : getter.Parameters.Length
            let parameters = (attempt.IsGenericMethod ? attempt.Construct([.. getter.TypeParameters]) : attempt).Parameters
            where inputs > 0 && parameters.Length == inputs + 1
                && parameters[0] is { RefKind: RefKind.None, Type.SpecialType: SpecialType.System_String }
                && parameters[1] is { RefKind: RefKind.Out, Type: var result } && SymbolEqualityComparer.Default.Equals(result, getter.ReturnType)
                && (implicitKey || getter.Parameters.Zip(parameters.RemoveAt(1), static (left, right)
                    => left.RefKind == right.RefKind && SymbolEqualityComparer.Default.Equals(left.Type, right.Type)).All(static same => same))
            select (Read: read, Contract: IsSame(read, child)
                ? (Attempt: attempt, Tests: [attempt], Removals: dropped, Keys: children)
                : (Attempt: attempt, Tests: tests, Removals: deleted, Keys: values))
        ).ToImmutableDictionary(static row => row.Read, static row => row.Contract, SymbolEqualityComparer.Default);

        return [new AnalyzerAction.MemberReference([.. contracts.Keys], (found, analysis) => {
            if (TargetSymbol(found) is not { } member
                || !contracts.TryGetValue(OriginalDeclaration(member), out (IMethodSymbol Attempt, ImmutableArray<ISymbol> Tests, ImmutableArray<ISymbol> Removals, IPropertySymbol? Keys) contract)
                || IsCapturedAsSyntax(found, host) || Handled(found, missing))
                return;

            (IOperation? Receiver, IOperation? Key, IOperation? Legacy, string? Inferred) read = found switch {
                IInvocationOperation call when IsSame(member, implicitEnum) && call.TargetMethod.TypeArguments is [{ TypeKind: TypeKind.Enum } enumeration]
                    => (call.Instance, null, null, enumeration.MetadataName),
                IInvocationOperation call => (call.Instance, Argument(call, 0), Argument(call, 1), null),
                IPropertyReferenceOperation { Arguments: [var index] } access when !IsWriteOnly(access) => (access.Instance, index.Value, null, null),
                _ => default,
            };
            if ((read.Key is null && read.Inferred is null) || read.Receiver is not { } receiver)
                return;

            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            ImmutableArray<IOperation> keys = read.Key is { } key ? flow.ReachingDefinitions(key) : [];
            bool Owned(IOperation owner) => flow.SameOrigin(receiver, owner, static _ => true);
            bool Spelled(ImmutableArray<IOperation> origins, object? text) => origins is [{ ConstantValue: { HasValue: true, Value: var stated } }] && Equals(stated, text);
            bool SameKey(IOperation stated)
                => read.Inferred is { } inferred ? Spelled(flow.ReachingDefinitions(stated), inferred)
                : keys is [{ ConstantValue: { HasValue: true, Value: var text } }] ? Spelled(flow.ReachingDefinitions(stated), text)
                : flow.SameOrigin(read.Key, stated, static _ => true);
            bool Listed(IOperation source)
                => flow.ReachingDefinitions(source) is [IPropertyReferenceOperation { Instance: { } owner } property] && IsSame(property.Property, contract.Keys) && Owned(owner);
            bool Tested(IOperation held)
                => SkipConversions(held) is IInvocationOperation test && (
                    (test.Instance is { } tested && Argument(test, 0) is { } stated && SameKey(stated) && Owned(tested)
                        && (IsOneOf(test.TargetMethod, contract.Tests)
                            || (IsSame(test.TargetMethod, contract.Attempt) && read.Legacy is { } legacy && Argument(test, 2) is { } old && flow.SameOrigin(legacy, old, static _ => true))))
                    || (IsOneOf(test.TargetMethod, contains) && test.Arguments.Length == (test.Instance is null ? 2 : 1)
                        && Argument(test, test.Arguments.Length - 1) is { } element && SameKey(element) && Receiver(test) is { } listed && Listed(listed)));
            bool Removed(IOperation held)
                => held is IInvocationOperation { Instance: { } edited } edit && IsOneOf(edit.TargetMethod, contract.Removals) && Owned(edited)
                && (Argument(edit, 0), edit.TargetMethod.TypeArguments) switch {
                        ( { } removed, _) => SameKey(removed),
                        (_, [{ MetadataName: var inferred }]) => read.Inferred is { } name ? string.Equals(name, inferred, StringComparison.Ordinal) : Spelled(keys, inferred),
                        _ => true,
                    };

            if (!Enumerated(found, read.Key, keys, projections, Listed)
                && (!flow.Guarded(found, (condition, outcome) => outcome && Tested(condition))
                    || flow.Before(found, held => Tested(held) || Removed(held)).Nearest.Any(held => Removed(held) && flow.Reaches(held, found, Tested))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UncheckedKeyRead, found.Syntax.GetLocation(), found.Syntax, DisplayName(contract.Attempt)));
        })];
    }

    private static bool Enumerated(IOperation read, IOperation? key, ImmutableArray<IOperation> origins, ImmutableArray<ISymbol> projections, Func<IOperation, bool> listed)
        => ((key is not null && Variable(SkipConversions(key)) is ILocalSymbol { IsForEach: true, RefKind: RefKind.None } iterator ? iterator
            : origins is [var origin] ? Variable(origin) : null) is { } variable && Iterate(read.Parent, static parent => parent.Parent)
            .TakeWhile(static parent => parent is not IAnonymousFunctionOperation and not ILocalFunctionOperation)
            .OfType<IForEachLoopOperation>().Any(loop => loop.Locals.Any(local => IsSame(local, variable)) && listed(loop.Collection)))
        || (origins is [IParameterReferenceOperation { Parameter: { Ordinal: 0, ContainingSymbol: var owner } }]
            && FirstAncestor<IAnonymousFunctionOperation>(read, static _ => true) is {
                Symbol: var selector, Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation projection } },
            }
            && IsSame(owner, selector) && IsOneOf(projection.TargetMethod, projections) && Receiver(projection) is { } source && listed(source));

    private static bool Handled(IOperation read, INamedTypeSymbol? missing)
        => Iterate(read.Parent, static parent => parent.Parent).TakeWhile(static parent => parent is not IAnonymousFunctionOperation and not ILocalFunctionOperation)
            .Any(parent => parent.Parent is ITryOperation attempt && parent == attempt.Body
                && attempt.Catches.Any(catchClause => IsSame(catchClause.ExceptionType, missing)
                    && SingleOperation(catchClause.Handler) is not IThrowOperation
                    && (catchClause.Filter is null || catchClause.Filter.ConstantValue is { HasValue: true, Value: true })));
}
