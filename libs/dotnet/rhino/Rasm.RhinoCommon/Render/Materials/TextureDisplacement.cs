using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextureDisplacement(int Channel, UnitsNet.Length Black, UnitsNet.Length White) {
    public bool Enabled { get; init; } = true;
    public Option<int> InitialQuality { get; init; }
    public Option<int> RefineSteps { get; init; }
    public Option<double> RefineSensitivity { get; init; }
    public Option<int> FinalMaxFaces { get; init; }
    public Option<int> Fairing { get; init; }
    public Option<UnitsNet.Angle> PostWeldAngle { get; init; }
    public Option<int> MeshMemoryLimit { get; init; }

    public IO<Unit> Assign(RhinoDoc doc, RenderTexture texture, Seq<Guid> objects)
        => objects.IsEmpty switch {
            true => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(RhinoObject))),
            false => Commits.Commit(doc, texture.Name, Contents.Attach(doc, texture) >> objects.Distinct().Strict().IterM(owner => {
                Seq<(string Name, object Value)> parameters = [
                    ("texture", texture.Id), ("channel", Channel),
                    ("black-point", Quantities.As(Black, doc.ModelUnits)), ("white-point", Quantities.As(White, doc.ModelUnits)),
                    .. Stated("sweep-pitch", InitialQuality), .. Stated("refine-steps", RefineSteps), .. Stated("refine-sensitivity", RefineSensitivity),
                    .. Stated("face-count-limit", FinalMaxFaces), .. Stated("face-count-limit-enabled", FinalMaxFaces.Map(static _ => true)),
                    .. Stated("fairing-amount", Fairing), .. Stated("fairing-enabled", Fairing.Map(static _ => true)),
                    .. Stated("post-weld-angle", PostWeldAngle.Map(static angle => angle.Degrees.ToDouble())), .. Stated("mesh-memory-limit", MeshMemoryLimit),
                    ("on", Enabled),
                ];
                return parameters.IterM(parameter => Calls.Of(() => doc.Objects.FindId(owner)).Bind(found =>
                    found.WriteParameter(MeshProviderIds.Displacement, parameter.Name, parameter.Value)));
            })).Map(static _ => unit).OnMainThread,
        };

    private static Seq<(string Name, object Value)> Stated<T>(string name, Option<T> value) where T : struct => value.Map(held => (name, (object)held)).ToSeq();

    public IO<Unit> Write(File3dmObject owner, Guid texture, LengthUnit units, Seq<int> faces = default)
        => IO.lift(() => {
            File3dmMeshModifiers modifiers = owner.Attributes.File3dmMeshModifiers;
            File3dmDisplacement modifier = modifiers.Displacement ?? modifiers.CreateDisplacement();
            double black = Quantities.As(Black, units);
            double white = Quantities.As(White, units);
            return faces switch {
                [] => Whole(),
                _ => Faces(toHashSet(modifier.GetSubItemFaceIndexes())),
            };

            Fin<Unit> Whole() {
                modifier.TextureId = texture;
                modifier.MappingChannel = Channel;
                modifier.BlackPoint = black;
                modifier.WhitePoint = white;
                _ = InitialQuality.Iter(value => modifier.InitialQuality = value);
                _ = RefineSteps.Iter(value => modifier.RefineSteps = value);
                _ = RefineSensitivity.Iter(value => modifier.RefineSensitivity = value);
                _ = FinalMaxFaces.Iter(value => (modifier.FinalMaxFaces, modifier.FinalMaxFacesOn) = (value, true));
                _ = Fairing.Iter(value => (modifier.Fairing, modifier.FairingOn) = (value, true));
                _ = PostWeldAngle.Iter(value => modifier.PostWeldAngle = value.Degrees.ToDouble());
                _ = MeshMemoryLimit.Iter(value => modifier.MeshMemoryLimit = value);
                modifier.On = Enabled;
                return unit;
            }

            Fin<Unit> Faces(HashSet<int> assigned) => faces.Distinct().Traverse(face => assigned.Contains(face)
                ? Updated(face)
                : Fault.Unless(modifier.AddSubItem(face, Enabled, texture, Channel, black, white), RhinoReason.Declined, face)).As().Map(static _ => unit);

            Fin<Unit> Updated(int face) {
                modifier.SetSubItemTexture(face, texture);
                modifier.SetSubItemMappingChannel(face, Channel);
                modifier.SetSubItemBlackPoint(face, black);
                modifier.SetSubItemWhitePoint(face, white);
                modifier.SetSubItemOn(face, Enabled);
                return unit;
            }
        });
}
