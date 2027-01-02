using Taraz.Rhino.Hosting;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HeadlessEventTests : RhinoRuleTest<HostModeRule> {
    [Fact]
    public Task StaticEventsCannotMatchTheSpecificHeadlessDocumentAHandlerWaitsFor()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;

        internal static class Batch {
            internal static void Count(RhinoDoc interactive, Action<RhinoDoc> populate, Action found) {
                using RhinoDoc document = RhinoDoc.CreateHeadless(null);
                using EventWatcher watcher = new(includeHeadlessDocuments: true);
                RhinoDoc batch = document;

                void Headless(object? sender, RhinoObjectEventArgs e) {
                    if (e.TheObject.Document.RuntimeSerialNumber != batch.RuntimeSerialNumber) return;
                    found();
                }

                void Interactive(object? sender, RhinoObjectEventArgs e) {
                    if (ReferenceEquals(e.TheObject.Document, interactive)) found();
                }

                {|TRH0110:RhinoDoc.AddRhinoObject += Headless|};
                RhinoDoc.AddRhinoObject += Interactive;
                watcher.AddRhinoObject += Headless;
                try {
                    populate(document);
                } finally {
                    RhinoDoc.AddRhinoObject -= Headless;
                    RhinoDoc.AddRhinoObject -= Interactive;
                }
            }
        }
        """);

    [Fact]
    public Task AReadOnlyWatcherCanExcludeTheHeadlessDocument()
        => VerifySourceAsync("""
            using System;
            using Rhino;
            using Rhino.DocObjects;

            internal static class Batch {
                private static EventWatcher Interactive { get; } = new(false);

                internal static void Subscribe(Action found) {
                    using var doc = RhinoDoc.CreateHeadless(null);
                    void Headless(object? sender, RhinoObjectEventArgs e) {
                        if (ReferenceEquals(e.TheObject.Document, doc)) found();
                    }

                    {|TRH0110:Interactive.AddRhinoObject += Headless|};
                }
            }
            """);
}
