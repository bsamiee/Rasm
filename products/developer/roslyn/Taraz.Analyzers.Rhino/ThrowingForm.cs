using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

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
        ImmutableArray<ISymbol> contains = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Contains)}");
        ImmutableDictionary<ISymbol, (IMethodSymbol Attempt, ImmutableArray<ISymbol> Tests, IPropertySymbol? Keys)> contracts = (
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
                                                                          && attempt.Name.StartsWith("TryGet", StringComparison.Ordinal) && !Same(attempt, childTest)
                                                                      select attempt).ToImmutableArray()
            from getter in methods.SelectMany(static row => row)
            let read = Member(getter)
            let implicitKey = Same(read, implicitEnum)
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
            select (Read: read, Contract: (Attempt: attempt, Tests: Same(read, child) ? [attempt] : tests, Keys: Same(read, child) ? children : values))
        ).ToImmutableDictionary(static row => row.Read, static row => row.Contract, SymbolEqualityComparer.Default);

        return [new AnalyzerAction.MemberReference([.. contracts.Keys], (found, analysis) => {
            if (Target(found) is not { } member
                || !contracts.TryGetValue(Declaration(member), out (IMethodSymbol Attempt, ImmutableArray<ISymbol> Tests, IPropertySymbol? Keys) contract)
                || Quoted(found, host) || Handled(found, missing))
                return;

            (IOperation? Receiver, IOperation? Key, IOperation? Legacy, string? Inferred) read = found switch {
                IInvocationOperation call when Same(member, implicitEnum) && call.TargetMethod.TypeArguments is [{ TypeKind: TypeKind.Enum } enumeration]
                    => (call.Instance, null, null, enumeration.MetadataName),
                IInvocationOperation call => (call.Instance, Argument(call, 0), Argument(call, 1), null),
                IPropertyReferenceOperation { Arguments: [var index] } access when !Overwritten(access) => (access.Instance, index.Value, null, null),
                _ => default,
            };
            if ((read.Key is null && read.Inferred is null) || read.Receiver is not { } receiver)
                return;

            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            IOperation Owner(IOperation instance)
                => instance is IConditionalAccessInstanceOperation
                    && Ancestor<IConditionalAccessOperation>(instance, static _ => true) is { Operation: var conditional } ? conditional : instance;
            ImmutableArray<IOperation> owners = flow.ReachingDefinitions(Owner(receiver));
            ImmutableArray<IOperation> keys = read.Key is { } key ? flow.ReachingDefinitions(key) : [];
            bool SameOrigins(ImmutableArray<IOperation> source, IOperation argument)
                => source is [var first] && flow.ReachingDefinitions(argument) is [var second] && (SameValue(first, second) || first.Syntax == second.Syntax
                    || (first.ConstantValue is { HasValue: true, Value: var constant } && second.ConstantValue is { HasValue: true, Value: var other } && Equals(constant, other)));
            bool SameKey(IOperation argument)
                => read.Inferred is { } inferred
                    ? flow.ReachingDefinitions(argument) is [{ ConstantValue: { HasValue: true, Value: string stated } }] && string.Equals(inferred, stated, StringComparison.Ordinal)
                    : SameOrigins(keys, argument);
            bool Listed(IOperation source)
                => flow.ReachingDefinitions(source) is [IPropertyReferenceOperation { Instance: { } owner } property]
                    && Same(property.Property, contract.Keys) && SameOrigins(owners, Owner(owner));
            bool Tested(IOperation condition, bool outcome)
                => outcome && Stripped(condition) is IInvocationOperation test
&& ((test.Instance is { } tested && SameOrigins(owners, Owner(tested)) && Argument(test, 0) is { } stated && SameKey(stated)
                        && (Among(test.TargetMethod, contract.Tests)
                            || (Same(test.TargetMethod, contract.Attempt) && read.Legacy is { } legacy && Argument(test, 2) is { } old && SameOrigins(flow.ReachingDefinitions(legacy), old))))
|| (Among(test.TargetMethod, contains) && test.Arguments.Length is 2
&& Receiver(test) is { } listed && Listed(listed) && Argument(test, 1) is { } element && SameKey(element)));

            if (!Enumerated(found, read.Key, keys, projections, Listed) && !flow.Guarded(found, Tested))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UncheckedKeyRead, found.Syntax.GetLocation(), found.Syntax, Label(contract.Attempt)));
        })];
    }

    private static bool Enumerated(IOperation read, IOperation? key, ImmutableArray<IOperation> origins, ImmutableArray<ISymbol> projections, Func<IOperation, bool> listed)
        => ((key is not null && Variable(Stripped(key)) is ILocalSymbol { IsForEach: true, RefKind: RefKind.None } iterator ? iterator
            : origins is [var origin] ? Variable(origin) : null) is { } variable && Chain(read.Parent, static parent => parent.Parent)
            .TakeWhile(static parent => parent is not IAnonymousFunctionOperation and not ILocalFunctionOperation)
            .OfType<IForEachLoopOperation>().Any(loop => loop.Locals.Any(local => Same(local, variable)) && listed(loop.Collection)))
        || (origins is [IParameterReferenceOperation { Parameter: { Ordinal: 0, ContainingSymbol: var owner } }]
            && Ancestor<IAnonymousFunctionOperation>(read, static _ => true) is {
                Symbol: var selector, Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation projection } },
            }
            && Same(owner, selector) && Among(projection.TargetMethod, projections) && Receiver(projection) is { } source && listed(source));

    private static bool Handled(IOperation read, INamedTypeSymbol? missing)
        => Chain(read.Parent, static parent => parent.Parent).TakeWhile(static parent => parent is not IAnonymousFunctionOperation and not ILocalFunctionOperation)
            .Any(parent => parent.Parent is ITryOperation attempt && parent == attempt.Body
                && attempt.Catches.Any(catchClause => Same(catchClause.ExceptionType, missing)
                    && Sole(catchClause.Handler) is not IThrowOperation
                    && (catchClause.Filter is null || catchClause.Filter.ConstantValue is { HasValue: true, Value: true })));
}
