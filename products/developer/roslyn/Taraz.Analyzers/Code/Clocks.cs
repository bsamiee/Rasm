using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ClockProjectionAnalyzer() : RuleAnalyzer(Descriptors.s_clockProjection) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? expression = types.Resolved(typeof(Expression<>));
        INamedTypeSymbol? caller = types.Resolved(typeof(CallerArgumentExpressionAttribute));
        INamedTypeSymbol? provider = types.GetOrCreateTypeByMetadataName("System.TimeProvider");
        INamedTypeSymbol? extensions = types.GetOrCreateTypeByMetadataName("NodaTime.Extensions.TimeProviderExtensions");
        INamedTypeSymbol? instant = types.GetOrCreateTypeByMetadataName("NodaTime.Instant");
        INamedTypeSymbol? zoned = types.GetOrCreateTypeByMetadataName("NodaTime.ZonedClock");
        INamedTypeSymbol? zoneType = types.GetOrCreateTypeByMetadataName("NodaTime.TimeZones.BclDateTimeZone");
        IPropertySymbol? zone = zoned?.GetMembers("Zone").OfType<IPropertySymbol>().SingleOrDefault();
        IMethodSymbol? read = Members(extensions, "GetCurrentInstant").SingleOrDefault(method => method.Parameters is [var clock] && Same(clock.Type, provider));
        IMethodSymbol? adapt = Members(extensions, "ToClock").SingleOrDefault();
        IMethodSymbol? adaptZone = Members(extensions, "ToZonedClock").SingleOrDefault(static method => method.Parameters.Length is 1);
        IMethodSymbol? clockRead = Members(types.GetOrCreateTypeByMetadataName("NodaTime.IClock"), "GetCurrentInstant").SingleOrDefault();
        IMethodSymbol? utc = Members(provider, "GetUtcNow").SingleOrDefault();
        IMethodSymbol? convert = Members(instant, "FromDateTimeOffset").SingleOrDefault();
        IMethodSymbol? toInstant = Members(types.GetOrCreateTypeByMetadataName("NodaTime.Extensions.DateTimeOffsetExtensions"), "ToInstant").SingleOrDefault();
        IMethodSymbol? resolveZone = Members(zoneType, "FromTimeZoneInfo").SingleOrDefault(static method => method.Parameters.Length is 1);
        IPropertySymbol? localZone = provider?.GetMembers("LocalTimeZone").OfType<IPropertySymbol>().SingleOrDefault();
        string? instantAccess = read is not null ? $"{read.ContainingType.Name}.{read.Name}(clock)" : null;
        string? zoneAccess = resolveZone is not null && localZone is not null ? $"{resolveZone.ContainingType.Name}.{resolveZone.Name}(clock.{localZone.Name})" : null;
        IEnumerable<Diagnostic> Projections(IOperation operation, OperationAnalysisContext context) => operation switch {
            _ when CapturesText(operation, caller) || Ancestor<IConversionOperation>(operation, cast => Same(cast.Type, expression)) is not null => [],
            IInvocationOperation { Instance: IInvocationOperation adapter } call
                when instantAccess is not null && Same(call.TargetMethod, clockRead) && Same(adapter.TargetMethod, adapt)
                    && NonNull(Receiver(adapter), context.CancellationToken) =>
                [Diagnostic.Create(Descriptors.s_clockProjection, call.Syntax.GetLocation(), instantAccess)],
            IInvocationOperation { Arguments: [{ Value: IInvocationOperation { Instance: { Syntax: not BaseExpressionSyntax } clock } now }] } call
                when instantAccess is not null && (Same(call.TargetMethod, convert) || Same(call.TargetMethod, toInstant))
                    && clock is not IConditionalAccessInstanceOperation && Overridden(now.TargetMethod).Any(method => Same(method, utc)) =>
                [Diagnostic.Create(Descriptors.s_clockProjection, call.Syntax.GetLocation(), instantAccess)],
            IPropertyReferenceOperation { Instance: IInvocationOperation adapted } readZone
                when zoneAccess is not null && Same(readZone.Property, zone) && Same(adapted.TargetMethod, adaptZone)
                    && NonNull(Receiver(adapted), context.CancellationToken) =>
                [Diagnostic.Create(Descriptors.s_clockProjection, readZone.Syntax.GetLocation(), zoneAccess)],
            _ => [],
        };
        return extensions is null || Sourced(extensions) || !string.Equals(extensions.ContainingAssembly.Identity.Name, "NodaTime", StringComparison.Ordinal)
            ? []
            : [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.PropertyReference], Projections)];

        static bool NonNull(IOperation? clock, CancellationToken token)
            => clock is not null && Stripped(clock) is not IConditionalAccessInstanceOperation and not { ConstantValue: { HasValue: true, Value: null } }
            && clock.SemanticModel?.GetTypeInfo(clock.Syntax, token).Nullability.FlowState is NullableFlowState.NotNull;
    }
}
