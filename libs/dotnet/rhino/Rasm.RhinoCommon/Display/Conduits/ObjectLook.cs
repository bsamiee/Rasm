using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing.Values;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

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

public sealed record ObjectScope {
    public ObjectType Geometry { get; init; } = ObjectType.AnyObject;
    public SelectionFilter Selection { get; init; }
    public Seq<Guid> Objects { get; init; }

    internal Func<RhinoObject, bool> Compile() {
        FrozenSet<Guid> ids = Objects.ToFrozenSet();
        return found => (Geometry is ObjectType.AnyObject || (found.ObjectType & Geometry) is not ObjectType.None)
            && (ids.Count is 0 || ids.Contains(found.Id)) && MatchesSelection(found);
    }

    internal void ApplyTo(DisplayConduit conduit) {
        conduit.GeometryFilter = Geometry;
        conduit.SetSelectionFilter(Selection is SelectionFilter.Selected or SelectionFilter.SelectedIncludingSubobjects,
            checkSubObjects: Selection is SelectionFilter.SelectedIncludingSubobjects);
        conduit.SetObjectIdFilter(Objects);
    }

    internal bool MatchesSelection(RhinoObject found)
        => Selection switch {
            SelectionFilter.Any => true,
            SelectionFilter.Selected => found.IsSelected(checkSubObjects: false) is not 0,
            SelectionFilter.SelectedIncludingSubobjects => found.IsSelected(checkSubObjects: true) is not 0,
            SelectionFilter.Unselected => found.IsSelected(checkSubObjects: true) is 0,
        };
}

public sealed record ObjectLook(ObjectScope Scope, Seq<LookEffect> Effects) {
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
            T result = written(rows);
            GC.KeepAlive(looks);
            return result;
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
    public sealed record Shaded(Material Material) : LookEffect;
    public sealed record Wireframe(Color Wire) : LookEffect {
        public int Width { get; init; } = 1;

        public Fraction FaceOpacity { get; init; }
        public Option<WireframeLines> Lines { get; init; }
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint ConstPointer(CommonObject value);

    internal unsafe rhino_look_effect Row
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
            Shaded { Material: var material } => new() { kind = rhino_look_kind.shaded, data = new() { material = (void*)ConstPointer(material) } },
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
