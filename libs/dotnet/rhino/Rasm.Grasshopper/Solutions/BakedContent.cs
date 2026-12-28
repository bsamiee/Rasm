using System.Collections.Specialized;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Digests;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Render.Fields;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record BakedContent(Guid Shape, Guid Dress, Guid Sheet, Guid Stored, ObjectMode Mode) {

    // --- [OBJECTS]

    internal static Guid Of(ManifestTable rows, RhinoObject owner)
        => ContentKeys.Of(nameof(RhinoObject), hash => hash.Id(Of(owner.Geometry)).Id(Of(rows, owner.Attributes))
            .Rows(Conversions.Rows(owner.SubobjectMaterialComponents), (held, part) => held.Integer((int)part.ComponentIndexType).Integer(part.Index)
                .Id(owner.GetRenderMaterial(part)?.Id ?? Guid.Empty))
            .Rows(toSeq(owner.GetTextureChannels()).Strict(), (held, channel) => {
                using TextureMapping? mapping = owner.GetTextureMapping(channel);
                return held.Integer(channel).Id(mapping?.Id ?? Guid.Empty);
            })).Id;

    internal static Guid Of(ManifestTable rows, File3dmObject owner)
        => ContentKeys.Of(nameof(RhinoObject), hash => hash.Id(Of(owner.Geometry)).Id(Of(rows, owner.Attributes))).Id;

    internal static Guid Of(ManifestTable rows, InstanceDefinition definition)
        => ContentKeys.Of(nameof(InstanceDefinition), hash => hash
            .Rows(Conversions.Rows(definition.GetObjects()).Map(member => Of(rows, member)).Strict(), static (held, member) => held.Id(member))).Id;

    // --- [SHAPES]

    internal static Guid Of(GeometryBase shape)
        => ContentKeys.Of(shape.GetType().Name, hash => ((shape.DataCRC(0u), shape.DataCRC(1u)) switch {
            (0u, 1u) when shape.ToJSON(options: null) is var json => hash.Text(JsonNode.Parse(json)?["data"]?.ToString() ?? json),
            (var crc, _) => hash.Integer(crc).Rows(Conversions.Rows(shape.GetBoundingBox(accurate: false).GetCorners()),
                static (held, corner) => held.Number(corner.X).Number(corner.Y).Number(corner.Z)),
        }).Rows(Texts(shape.UserStringCount, shape.GetUserStrings), static (held, row) => held.Text(row.Key).Text(row.Value))).Id;

    // --- [ATTRIBUTES]

    internal static Guid Of(ManifestTable rows, ObjectAttributes attributes)
        => ContentKeys.Of(nameof(ObjectAttributes), hash => {
            using SectionStyle? section = attributes.GetCustomSectionStyle();
            return hash.Text(attributes.Name ?? "").Text(attributes.Url ?? "").Id(Row<Layer>(rows, attributes.LayerIndex))
                .Integer(attributes.WireDensity).Integer(attributes.DisplayOrder)
                .Integer((int)attributes.ColorSource).Integer(attributes.ObjectColor.ToArgb())
                .Integer((int)attributes.LinetypeSource).Id(Row<Linetype>(rows, attributes.LinetypeIndex)).Number(attributes.LinetypePatternScale)
                .Integer((int)attributes.PlotColorSource).Integer(attributes.PlotColor.ToArgb())
                .Integer((int)attributes.PlotWeightSource).Number(attributes.PlotWeight)
                .Integer((int)attributes.MaterialSource).Id(Conversions.Unset(Found<Material>(rows, attributes.MaterialIndex)
                    .Filter(_ => attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject).Map(static row => row.RenderMaterialInstanceId)))
                .Integer((int)attributes.SectionAttributesSource).Id(Row<SectionStyle>(rows, attributes.SectionStyleIndex))
                .Rows(Optional(section).ToSeq(), (held, style) => held.Id(Row<HatchPattern>(rows, style.HatchIndex)).Number(style.HatchRotationRadians).Number(style.HatchScale))
                .Rows(Texts(attributes.UserStringCount, attributes.GetUserStrings), static (held, row) => held.Text(row.Key).Text(row.Value));
        }).Id;

    private static Option<T> Found<T>(ManifestTable rows, int index) where T : ModelComponent => Conversions.Present(index).Bind(at => Optional(rows.FindIndex<T>(at)));

    private static Guid Row<T>(ManifestTable rows, int index) where T : ModelComponent => Conversions.Unset(Found<T>(rows, index).Map(static row => row.Id));

    private static Seq<(string Key, string Value)> Texts(int count, Func<NameValueCollection> read) {
        NameValueCollection held = count is 0 ? [] : read();
        return toSeq(Conversions.Rows(held.AllKeys).Order(StringComparer.Ordinal)).Map(key => (key, held[key] ?? "")).Strict();
    }

    // --- [MATERIALS]

    internal static Guid Of(RenderContent content)
        => ContentKeys.Of(nameof(RenderContent), hash => hash.Rows(Contents.Tree(content), static (tree, part) => tree.Id(part.TypeId).Text(part.ChildSlotName ?? "")
            .Rows(toSeq(part.Fields.Cast<Field>().Select(static field => (field.Name, Value: Stated(field.ValueAsObject()))).OrderBy(static row => row.Name, StringComparer.Ordinal)).Strict(),
                static (held, row) => held.Text(row.Name).Text(row.Value)))).Id;

    internal static Guid Of(MaterialPlacement placement)
        => ContentKeys.Of(placement.GetType().Name, JsonSerializer.SerializeToUtf8Bytes(placement, placement.GetType(), DictionaryCodec.Options)).Id;

    private static string Stated(object? value)
        => value switch {
            string text when Path.IsPathFullyQualified(text) => Path.GetFileName(text),
            byte[] bytes => Convert.ToBase64String(bytes),
            Color4f color => string.Create(CultureInfo.InvariantCulture, $"{color.R} {color.G} {color.B} {color.A}"),
            _ => string.Create(CultureInfo.InvariantCulture, $"{value}"),
        };
}
