# [TRZ2036]

Choose the overload and options that use the supplied values. `Mesh.Reduce` reads the cancel token and progress reporter of `ReduceMeshParameters` in unthreaded mode.

Rhino reads explicit rail parameters on the legacy sweep path. Mesh splitting and boolean reports require their respective request flags before the operation.

Read overlap intervals and second endpoints on overlap events. Pass the projection plane to `ClosedCurveOrientation` when the curve was projected to World YZ or World ZX.

Check `InUse(2)` before `Delete` or `Purge` removes a block definition. `InUse(0)` counts top-level references, and both members remove a definition nested in another one. TRZ2036 accepts any other containment check in the same member.

Call `IsValidGeometry` after `IsValidTopology` returns true, and `IsValidTolerancesAndFlags` after `IsValidGeometry` returns true. Pass tangent and curvature constraints of `CreateVariationalPatch` as edges, because internal curves constrain position.

`SetChildSlotParameter` and `SetExtraRequirementParameter` return `false` for a number, string, or other plain value on content that keeps the base member. Pass the object a render parameter reader returned.

Call `BoundingBox.Transform` on a copy of the box when a transform can turn it. Transformed corners bound the result of a move or an axis scale alone.

Flip a plane after `Plane.Transform` applies a mirror and before a clipping plane reads it. `Plane.Transform` rebuilds the normal from both mirrored axes, so the normal faces the opposite side.

Measure the radius of `RotationGripUserInterfaceObject` in pixels, for example between `WorldToClient` points.

Convert an arc or a revolution with `ToNurbsCurve` or `ToNurbsSurface` before a shear, projection, or uneven scale. `GeometryBase.Transform` returns `true` and keeps an arc circular. `MakeDeformable` returns `false` for geometry it cannot convert.

Pass the same group to `ViewUserInterfaceTable.Add` and `RemoveByGroupId`. Set a value on the parameter `AddHidden` members return, or pass `Requirement.MayBeMissing`.

Compare point locations directly. A point's `DataCRC` can stay the same after a move. `File3dmObjectTable.Add` and the custom point constructor copy the coordinates of a point, so attach user data to the stored geometry.

Register a plug-in's managed user data classes before reading the archive and retrieve them with `UserData.Find`. `TryReadUserData` opens an archive for an unknown class only.

Read the resulting viewport mode or hidden detail set to check an override. The setter can return `false` on a successful first insertion.

## [01]-[REPORTS]

```csharp
static bool Reduced(Mesh mesh, CancellationToken token)
    => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token }, threaded: true);

static bool Removed(RhinoDoc document, InstanceDefinition definition)
    => !definition.InUse(0) && document.InstanceDefinitions.Delete(definition.Index, deleteReferences: false, quiet: true);

static BoundingBox Turned(BoundingBox box, Transform xform)
    => new(xform * box.Min, xform * box.Max);
```

## [02]-[KEEPS]

```csharp
static bool Reduced(Mesh mesh, CancellationToken token)
    => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token });

static bool Removed(RhinoDoc document, InstanceDefinition definition)
    => !definition.InUse(0) && !definition.InUse(2) && document.InstanceDefinitions.Delete(definition.Index, deleteReferences: false, quiet: true);

static BoundingBox Turned(BoundingBox box, Transform xform)
    => box.Transform(xform) ? box : BoundingBox.Unset;
```
