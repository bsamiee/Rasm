using System.Collections.Generic;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Input.Custom;
using static Rhino.DocObjects.Custom.UserData;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDefinedObject {
    public Fin<RhinoObject> Renewed(GeometryBase geometry);
}

public abstract class DefinedCurveObject<TSelf, T> : CustomCurveObject, IDefinedObject
    where TSelf : DefinedCurveObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedCurveObject() { }
    protected DefinedCurveObject(Curve curve) : base(curve) { }

    Fin<RhinoObject> IDefinedObject.Renewed(GeometryBase geometry) => TSelf.Definition.Shell(geometry);
    protected sealed override void OnTransform(Transform transform) => _ = TSelf.Definition.Moved(this, transform);
    protected sealed override void OnSpaceMorph(SpaceMorph morph) => _ = TSelf.Definition.Moved(this, morph);
    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);
    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));
    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));
    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
    protected sealed override void OnAddToDocument(RhinoDoc doc) => TSelf.Definition.AddedToDocument(this, doc, () => base.OnAddToDocument(doc));
    protected sealed override void OnDeleteFromDocument(RhinoDoc doc) => TSelf.Definition.DeletedFromDocument(this, doc, () => base.OnDeleteFromDocument(doc));
    protected sealed override void OnSelectionChanged() => TSelf.Definition.SelectionUpdated(this, base.OnSelectionChanged);
}

public abstract class DefinedMeshObject<TSelf, T> : CustomMeshObject, IDefinedObject
    where TSelf : DefinedMeshObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedMeshObject() { }
    protected DefinedMeshObject(Mesh mesh) : base(mesh) { }

    Fin<RhinoObject> IDefinedObject.Renewed(GeometryBase geometry) => TSelf.Definition.Shell(geometry);
    protected sealed override void OnTransform(Transform transform) => _ = TSelf.Definition.Moved(this, transform);
    protected sealed override void OnSpaceMorph(SpaceMorph morph) => _ = TSelf.Definition.Moved(this, morph);
    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);
    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));
    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));
    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
    protected sealed override void OnAddToDocument(RhinoDoc doc) => TSelf.Definition.AddedToDocument(this, doc, () => base.OnAddToDocument(doc));
    protected sealed override void OnDeleteFromDocument(RhinoDoc doc) => TSelf.Definition.DeletedFromDocument(this, doc, () => base.OnDeleteFromDocument(doc));
    protected sealed override void OnSelectionChanged() => TSelf.Definition.SelectionUpdated(this, base.OnSelectionChanged);
}

public abstract class DefinedBrepObject<TSelf, T> : CustomBrepObject, IDefinedObject
    where TSelf : DefinedBrepObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedBrepObject() { }
    protected DefinedBrepObject(Brep brep) : base(brep) { }

    Fin<RhinoObject> IDefinedObject.Renewed(GeometryBase geometry) => TSelf.Definition.Shell(geometry);
    protected sealed override void OnTransform(Transform transform) => _ = TSelf.Definition.Moved(this, transform);
    protected sealed override void OnSpaceMorph(SpaceMorph morph) => _ = TSelf.Definition.Moved(this, morph);
    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);
    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));
    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));
    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
    protected sealed override void OnAddToDocument(RhinoDoc doc) => TSelf.Definition.AddedToDocument(this, doc, () => base.OnAddToDocument(doc));
    protected sealed override void OnDeleteFromDocument(RhinoDoc doc) => TSelf.Definition.DeletedFromDocument(this, doc, () => base.OnDeleteFromDocument(doc));
    protected sealed override void OnSelectionChanged() => TSelf.Definition.SelectionUpdated(this, base.OnSelectionChanged);
}

public abstract class DefinedPointObject<TSelf, T> : CustomPointObject, IDefinedObject
    where TSelf : DefinedPointObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedPointObject() { }
    protected DefinedPointObject(Point point) : base(point) {
        if (!point.HasUserData || PointGeometry.HasUserData) return;
        using GeometryBase copy = point.Duplicate();
        MoveUserDataTo(PointGeometry, MoveUserDataFrom(copy), append: false);
    }

    Fin<RhinoObject> IDefinedObject.Renewed(GeometryBase geometry) => TSelf.Definition.Shell(geometry);
    protected sealed override void OnTransform(Transform transform) => _ = TSelf.Definition.Moved(this, transform);
    protected sealed override void OnSpaceMorph(SpaceMorph morph) => _ = TSelf.Definition.Moved(this, morph);
    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);
    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));
    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));
    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
    protected sealed override void OnAddToDocument(RhinoDoc doc) => TSelf.Definition.AddedToDocument(this, doc, () => base.OnAddToDocument(doc));
    protected sealed override void OnDeleteFromDocument(RhinoDoc doc) => TSelf.Definition.DeletedFromDocument(this, doc, () => base.OnDeleteFromDocument(doc));
    protected sealed override void OnSelectionChanged() => TSelf.Definition.SelectionUpdated(this, base.OnSelectionChanged);
}
