using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Presentation.Editing.Values;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionFilter {
    Any = (int)rhino_selection_scope.any,
    Selected = (int)rhino_selection_scope.selected,
    SelectedIncludingSubobjects = (int)rhino_selection_scope.selected_including_subobjects,
    Unselected = (int)rhino_selection_scope.unselected,
}

[Flags]
public enum WireframeLines {
    None = (int)rhino_wireframe_lines.none,
    Edges = (int)rhino_wireframe_lines.edges,
    Boundary = (int)rhino_wireframe_lines.boundary,
    NonManifold = (int)rhino_wireframe_lines.nonmanifold,
    Isocurves = (int)rhino_wireframe_lines.isocurves,
    MeshWires = (int)rhino_wireframe_lines.mesh_wires,
    SmoothSubD = (int)rhino_wireframe_lines.smooth_subd,
    TangentEdges = (int)rhino_wireframe_lines.tangent_edges,
    TangentSeams = (int)rhino_wireframe_lines.tangent_seams,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectScope {
    public ObjectType Geometry { get; init; } = ObjectType.AnyObject;
    public SelectionFilter Selection { get; init; }
    public Seq<Guid> Objects { get; init; }

    internal bool NeedsManagedSelectionCheck => Selection is SelectionFilter.Unselected;

    internal Func<RhinoObject, bool> Compile() {
        ObjectType geometry = Geometry;
        FrozenSet<Guid> ids = Objects.ToFrozenSet();
        bool anyGeometry = geometry is ObjectType.AnyObject;
        bool anyObject = ids.Count is 0;
        SelectionFilter selection = Selection;
        return found => (anyGeometry || (found.ObjectType & geometry) is not ObjectType.None)
            && (anyObject || ids.Contains(found.Id))
            && MatchesSelection(selection, found);
    }

    internal bool Accepts(RhinoObject found) => MatchesSelection(Selection, found);

    internal void ApplyTo(DisplayConduit conduit, Guid[] objectIds) {
        conduit.GeometryFilter = Geometry;
        conduit.SetSelectionFilter(
            Selection is SelectionFilter.Selected or SelectionFilter.SelectedIncludingSubobjects,
            checkSubObjects: Selection is SelectionFilter.SelectedIncludingSubobjects);
        conduit.SetObjectIdFilter(objectIds);
    }

    private static bool MatchesSelection(SelectionFilter selection, RhinoObject found)
        => selection switch {
            SelectionFilter.Any => true,
            SelectionFilter.Selected => found.IsSelected(checkSubObjects: false) is not 0,
            SelectionFilter.SelectedIncludingSubobjects => found.IsSelected(checkSubObjects: true) is not 0,
            SelectionFilter.Unselected => found.IsSelected(checkSubObjects: true) is 0,
        };
}

public sealed record ObjectLook(ObjectScope Scope, Seq<LookEffect> Effects) {

    // --- [VALIDATION]

    internal Fin<Unit> Validate()
        => Conversions.Known(Scope.Selection)
            .Bind(_ => Effects.Traverse(static effect => effect.Validate()).As())
            .Map(static _ => unit);

    // --- [ROWS]

    internal static unsafe T Rows<T>(Seq<ObjectLook> looks, Func<ReadOnlySpan<rhino_object_look>, T> written) {
        Guid[] objects = [.. looks.Bind(static look => look.Scope.Objects)];
        rhino_look_effect[] effects = [.. looks.Bind(static look => look.Effects).Map(static effect => effect.Row)];
        fixed (Guid* ids = objects)
        fixed (rhino_look_effect* entries = effects) {
            (nint firstObject, nint firstEffect) = ((nint)ids, (nint)entries);
            rhino_object_look[] rows = [.. looks.Zip(
                looks.Scan((Object: 0, Effect: 0), static (at, look) => (at.Object + look.Scope.Objects.Count, at.Effect + look.Effects.Count)),
                (look, at) => new rhino_object_look {
                    scope = new() {
                        objects = (Guid*)firstObject + at.Object,
                        count = (nuint)look.Scope.Objects.Count,
                        geometry = look.Scope.Geometry,
                        selection = (rhino_selection_scope)look.Scope.Selection,
                    },
                    effects = (rhino_look_effect*)firstEffect + at.Effect,
                    effect_count = (nuint)look.Effects.Count,
                })];
            return written(rows);
        }
    }
}

public closed record LookEffect {
    public sealed record Tinted(Color Color) : LookEffect;
    public sealed record Faded(Color Toward, float Amount) : LookEffect;
    public sealed record Dithered(float Amount) : LookEffect;
    public sealed record Hatched(float Strength, float WidthInPixels) : LookEffect;
    public sealed record Edged(Color Edge, Color Silhouette) : LookEffect;
    public sealed record Placed(Transform Motion) : LookEffect;
    public sealed record Hidden : LookEffect;
    public sealed record Wireframe(Color Wire) : LookEffect {
        public int Width {
            get;
            init => field = Fault.Unless(value > 0, RhinoReason.OutOfRange, value).Map(_ => value).ThrowIfFail();
        } = 1;

        public Fraction FaceOpacity { get; init; }
        public Option<WireframeLines> Lines { get; init; }
    }

    internal Fin<Unit> Validate()
        => this switch {
            Faded { Amount: var amount } => Fault.Unless(float.IsFinite(amount) && amount is >= 0f and <= 1f, RhinoReason.OutOfRange, amount),
            Dithered { Amount: var amount } => Fault.Unless(float.IsFinite(amount) && amount is >= 0f and <= 1f, RhinoReason.OutOfRange, amount),
            Hatched { Strength: var strength, WidthInPixels: var width } => Fault.Unless(
                float.IsFinite(strength) && strength is >= 0f and <= 1f && float.IsFinite(width) && width >= 0f,
                RhinoReason.OutOfRange, (strength, width)),
            Placed { Motion: var motion } => Fault.Unless(motion.IsValid, RhinoReason.Invalid, motion),
            Tinted or Edged or Hidden or Wireframe => unit,
        };

    internal rhino_look_effect Row
        => this switch {
            Tinted { Color: var color } => new() { kind = rhino_look_kind.tinted, data = new() { tint = Native.Argb(color) } },
            Faded { Toward: var toward, Amount: var amount }
                => new() { kind = rhino_look_kind.faded, data = new() { fade = new() { toward = Native.Argb(toward), amount = amount } } },
            Dithered { Amount: var amount } => new() { kind = rhino_look_kind.dithered, data = new() { dither = amount } },
            Hatched { Strength: var strength, WidthInPixels: var width }
                => new() { kind = rhino_look_kind.hatched, data = new() { hatch = new() { strength = strength, width = width } } },
            Edged { Edge: var edge, Silhouette: var silhouette }
                => new() { kind = rhino_look_kind.edged, data = new() { edges = new() { edge = Native.Argb(edge), silhouette = Native.Argb(silhouette) } } },
            Placed { Motion: var motion } => new() { kind = rhino_look_kind.placed, data = new() { pose = motion } },
            Hidden => new() { kind = rhino_look_kind.hidden },
            Wireframe { Wire: var wire, Width: var width, FaceOpacity: var faceOpacity, Lines: var lines } => new() {
                kind = rhino_look_kind.wireframe,
                data = new() {
                    wireframe = new() {
                        wire = Native.Argb(wire), width = width, face_opacity = (float)faceOpacity,
                        lines = (rhino_wireframe_lines)lines.IfNone(WireframeLines.None), override_lines = lines.IsSome,
                    },
                },
            },
        };
}
