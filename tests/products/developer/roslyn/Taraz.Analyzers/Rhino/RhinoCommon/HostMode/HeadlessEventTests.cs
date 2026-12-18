using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon.HostMode;

public sealed class HeadlessEventTests : CodeFixVerifier<HeadlessEventRule, RhinoCodeFix, CSharpCodeFixTest<HeadlessEventRule, RhinoCodeFix>, DefaultVerifier> {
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

                {|TRZ2044:RhinoDoc.AddRhinoObject += Headless|};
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
}
