using System.IO.Hashing;
using Rasm.Storage.Digests;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AttributeContent {
    internal static bool SameManaged(ObjectAttributes left, ObjectAttributes right)
        => string.Equals(left.ToJSON(options: null), right.ToJSON(options: null), StringComparison.Ordinal);

    internal static UInt128 HashManaged(ObjectAttributes attributes)
        => ContentKeys.Of(nameof(ObjectAttributes), hash => {
            using Linetype? customLinetype = attributes.GetCustomLinetype();
            using SectionStyle? customSection = attributes.GetCustomSectionStyle();
            using MeshingParameters? customMesh = attributes.CustomMeshingParameters;
            bool hasActive = attributes.GetActiveInViewportOverrides(out Guid[]? activeIds, out bool active);
            Plane frame = attributes.ObjectFrame();
            XxHash128 head = ComponentContent.AppendText(ComponentContent.AppendText(hash.Id(attributes.ObjectId), attributes.Name), attributes.Url)
                .Integer(attributes.LayerIndex).Integer(attributes.LinetypeIndex).Integer(attributes.MaterialIndex).Integer(attributes.SectionStyleIndex)
                .Integer(attributes.DisplayOrder).Integer(attributes.WireDensity).Id(attributes.ViewportId).Id(attributes.MarkupId)
                .Integer((int)attributes.Mode).Integer(Convert.ToInt32(attributes.Visible))
                .Integer(Convert.ToInt32(attributes.CastsShadows)).Integer(Convert.ToInt32(attributes.ReceivesShadows))
                .Integer((int)attributes.Space).Integer((int)attributes.ColorSource).Integer((int)attributes.PlotColorSource)
                .Integer((int)attributes.PlotWeightSource).Integer((int)attributes.MaterialSource).Integer((int)attributes.LinetypeSource)
                .Integer((int)attributes.SectionAttributesSource).Integer((int)attributes.ObjectDecoration).Integer((int)attributes.ClippingPlaneLabelStyle)
                .Integer(attributes.ObjectColor.ToArgb()).Integer(attributes.PlotColor.ToArgb()).Number(attributes.PlotWeight)
                .Number(attributes.LinetypePatternScale).Integer(attributes.HatchBackgroundFillColor.ToArgb()).Integer(attributes.HatchBackgroundFillPrintColor.ToArgb())
                .Integer(Convert.ToInt32(attributes.HatchBoundaryVisible)).Integer(attributes.HatchBoundaryColor.ToArgb()).Integer(attributes.HatchBoundaryPlotColor.ToArgb())
                .Integer((int)attributes.HatchBoundaryColorSource).Integer((int)attributes.HatchBoundaryPlotColorSource)
                .Number(attributes.HatchBoundaryPlotWeightMillimeters).Integer(Convert.ToInt32(attributes.DetailBackgroundVisible))
                .Rows((Seq(Guid.Empty) + ComponentContent.OpenViewportIds()).Filter(attributes.HasDisplayModeOverride).Strict(),
                    (held, viewport) => held.Id(viewport).Id(attributes.GetDisplayModeOverride(viewport)))
                .Integer(Convert.ToInt32(attributes.EnableCustomMeshingParameters))
                .Rows(toSeq(attributes.GetGroupList() ?? []), static (held, group) => held.Integer(group))
                .Rows(toSeq((attributes.GetHideInDetailOverrides() ?? []).Order()), static (held, id) => held.Id(id))
                .Integer(Convert.ToInt32(hasActive))
                .Integer(Convert.ToInt32(hasActive && active))
                .Rows(hasActive ? toSeq((activeIds ?? []).Order()) : Seq<Guid>(), static (held, id) => held.Id(id))
                .Rows(toSeq(attributes.Decals).Strict(), static (held, decal) => {
                    using Decal read = decal;
                    return held.Integer(read.CRC);
                })
                .Rows(toSeq(attributes.MaterialRefs.OrderBy(static entry => entry.Key)).Strict(), static (held, entry) => {
                    using MaterialRef row = entry.Value;
                    return held.Id(row.PlugInId).Id(row.FrontFaceMaterialId).Id(row.BackFaceMaterialId)
                        .Integer((int)row.MaterialSource).Integer(row.FrontFaceMaterialIndex).Integer(row.BackFaceMaterialIndex);
                });
            XxHash128 framed = frame.IsValid
                ? head.Integer(1).Number(frame.Origin.X).Number(frame.Origin.Y).Number(frame.Origin.Z)
                    .Number(frame.XAxis.X).Number(frame.XAxis.Y).Number(frame.XAxis.Z)
                    .Number(frame.YAxis.X).Number(frame.YAxis.Y).Number(frame.YAxis.Z)
                : head.Integer(0);
            XxHash128 lined = customLinetype is null ? framed.Integer(0) : ComponentContent.AppendLinetype(framed.Integer(1), customLinetype);
            XxHash128 sectioned = customSection is null ? lined.Integer(0) : ComponentContent.AppendSectionStyle(lined.Integer(1), customSection);
            XxHash128 meshed = customMesh is null
                ? sectioned.Integer(0)
                : sectioned.Integer(1).Number(customMesh.Tolerance).Number(customMesh.RelativeTolerance).Number(customMesh.MinimumTolerance)
                    .Number(customMesh.MinimumEdgeLength).Number(customMesh.MaximumEdgeLength).Number(customMesh.GridAspectRatio)
                    .Number(customMesh.GridAngle).Number(customMesh.GridAmplification).Number(customMesh.RefineAngle)
                    .Integer(customMesh.GridMinCount).Integer(customMesh.GridMaxCount).Integer((int)customMesh.TextureRange)
                    .Integer(Convert.ToInt32(customMesh.JaggedSeams)).Integer(Convert.ToInt32(customMesh.RefineGrid))
                    .Integer(Convert.ToInt32(customMesh.SimplePlanes)).Integer(Convert.ToInt32(customMesh.ComputeCurvature))
                    .Integer(Convert.ToInt32(customMesh.ClosedObjectPostProcess)).Integer(Convert.ToInt32(customMesh.DoublePrecision));
            return ComponentContent.AppendUserData(ComponentContent.AppendUserStrings(meshed, attributes.UserStringCount, attributes.GetUserStrings), attributes);
        });
}
