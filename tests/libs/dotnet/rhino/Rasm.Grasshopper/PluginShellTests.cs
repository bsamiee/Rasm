using System.Reflection;
using Grasshopper2.Framework;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PluginShellTests {
    [Fact]
    public Task StartupReportsUnloadedPluginsAndEveryManagedFailureWithItsCause()
        => RhinoHost.RunAsync(IO.lift(static environment => {
            const string FailedLocation = "Geometry.gh2";
            const string PendingLocation = "ModelChecks.gh2";
            ReflectionTypeLoadException dependency = new([null, null], [new FileNotFoundException("GeometryData.dll"), new MissingMethodException("ReadShape")]);
            FormatException declaration = new("Invalid section definition");
            Plugins plugins = Plugins.Empty.AddScopedLocation(FailedLocation).AddScopedLocation(PendingLocation)
                .AddFailedLocation(FailedLocation, new FailureInfo(FailedLocation, "Geometry could not load its types", FailureKind.VersioningMismatch, dependency));
            Seq<Fin<Type>> registrations = PluginShell.Registered([
                new Hosted.Data(typeof(PlaneSurface), IO.fail<(Type Host, Guid Id)>(Error.New(declaration)), static () => unit),
                new Hosted.Data(typeof(NurbsSurface), IO.fail<(Type Host, Guid Id)>(Error.New("The definition has no serialization identity")), static () => unit),
            ]);
            Fin<Unit> startup = IO.lift(() => GrasshopperHost.Startup(unit, plugins, LoadState.Core, registrations)).RunSafe(environment);

            InvalidOperationException startupFailure = Assert.Throws<InvalidOperationException>(() => startup.ThrowIfFail());
            Assert.Same(startupFailure, startup.RequireFailure().ToException());
            Assert.Collection(Assert.IsType<AggregateException>(startupFailure.InnerException).InnerExceptions,
                failed => {
                    Assert.Equal($"({FailedLocation}, {nameof(FailureKind.VersioningMismatch)}) {RhinoReason.Failed.Message}", failed.Message);
                    Assert.Same(dependency, failed.InnerException?.InnerException);
                },
                static pending => Assert.Equal($"{PendingLocation} {RhinoReason.Unfinished.Message}", pending.Message),
                malformed => {
                    Assert.Equal($"{typeof(PlaneSurface)} {RhinoReason.Declined.Message}", malformed.Message);
                    Assert.Same(declaration, malformed.InnerException);
                },
                static unidentified => {
                    Assert.Equal($"{typeof(NurbsSurface)} {RhinoReason.Declined.Message}", unidentified.Message);
                    Assert.Equal("The definition has no serialization identity", unidentified.InnerException?.Message);
                });
            return unit;
        }).OnMainThread);

    [Fact]
    public Task AThrowingRegistrationKeepsEarlierRefusalsAndStillRegistersLaterMarkers()
        => RhinoHost.RunAsync(IO.lift(static () => {
            InvalidOperationException thrown = new("Host construction failed");
            Seq<Fin<Type>> rows = PluginShell.Registered([
                new Hosted.Data(typeof(PlaneSurface), IO.fail<(Type Host, Guid Id)>(Error.New("The definition has no serialization identity")), static () => unit),
                new Hosted.Object(typeof(NurbsSurface), () => throw thrown),
                Hosting.Object<Subtraction>(),
            ]);
            Seq<Fault<RhinoReason>> refused = rows.Partition().Fails.Map(static error => Assert.IsType<Fault<RhinoReason>>(error)).Strict();
            Assert.All(refused, static fault => Assert.Equal(Some(RhinoReason.Declined), fault.Reason));
            Assert.Equal(Seq<object?>(typeof(PlaneSurface), typeof(NurbsSurface)), refused.Map(static fault => fault.Subject));
            Assert.Equal(Some<Exception>(thrown), refused[1].Inner.Map(static inner => inner.ToException()));
            Assert.Contains(Assert.IsType<Hosted.Object>(Hosting.Object<Subtraction>()).Host().Map(static made => made.Host), rows);
        }).OnMainThread);
}
