using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ForeignInstanceIndexTests : CSharpAnalyzerVerifier<ForeignInstanceIndexAnalyzer> {
    [Fact]
    public Task ReportsForeignTableSlotsOnlyWhenTheDocumentsAreDistinct()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;
        using Rhino.DocObjects.Tables;
        using Rhino.Geometry;

        internal static class Instances {
            internal static Guid Distinct() {
                using RhinoDoc source = RhinoDoc.CreateHeadless(null);
                using RhinoDoc destination = RhinoDoc.CreateHeadless(null);
                InstanceDefinition definition = source.InstanceDefinitions.Find("Frame");
                int index = definition.Index;
                ObjectTable objects = destination.Objects;
                return {|#0:objects.AddInstanceObject(index, Transform.Identity)|};
            }

            internal static Guid Guarded(RhinoDoc source, RhinoDoc destination) {
                InstanceDefinition definition = source.InstanceDefinitions[1];
                uint sourceSerial = source.RuntimeSerialNumber;
                uint destinationSerial = destination.RuntimeSerialNumber;
                return sourceSerial == destinationSerial
                    ? Guid.Empty
                    : {|#1:destination.Objects.AddInstanceObject(definition.Index, Transform.Identity)|};
            }

            internal static Guid SameTable(RhinoDoc document) {
                RhinoDoc alias = document;
                return alias.Objects.AddInstanceObject(document.InstanceDefinitions.Find("Frame").Index, Transform.Identity);
            }

            internal static Guid Resolved(RhinoDoc source, RhinoDoc destination) {
                InstanceDefinition definition = source.InstanceDefinitions.Find("Frame");
                InstanceDefinition local = destination.InstanceDefinitions.Find(definition.Id, true);
                return destination.Objects.AddInstanceObject(local.Index, Transform.Identity);
            }

            internal static Guid Unknown(RhinoDoc source, RhinoDoc destination, InstanceDefinition supplied)
                => destination.Objects.AddInstanceObject(
                    (source.InstanceDefinitions.Find("Frame") ?? supplied).Index, Transform.Identity);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("objects.AddInstanceObject(index, Transform.Identity)"),
        Diagnostic().WithLocation(1).WithArguments("destination.Objects.AddInstanceObject(definition.Index, Transform.Identity)"));
}
