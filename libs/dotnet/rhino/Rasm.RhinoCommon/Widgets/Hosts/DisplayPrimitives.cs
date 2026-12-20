using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using System.Collections.Generic;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rhino.DocObjects;
using SkiaSharp;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed unsafe class DisplayPrimitives(DisplayRows rows, DisplayPrograms programs, DisplayStyles styles) {
    private readonly Pool<rhino_graduation> _graduations = rows.Pool<rhino_graduation>(rhino_display_pool.graduations);
    private readonly Pool<rhino_label_place> _labelPlaces = rows.Pool<rhino_label_place>(rhino_display_pool.label_places);
    private readonly Pool<rhino_rail> _rails = rows.Pool<rhino_rail>(rhino_display_pool.rails);
    private readonly Pool<rhino_motion> _motions = rows.Pool<rhino_motion>(rhino_display_pool.motions);
    private readonly Pool<rhino_join> _joins = rows.Pool<rhino_join>(rhino_display_pool.joins);
    private readonly Pool<rhino_snap_curve> _snapCurves = rows.Pool<rhino_snap_curve>(rhino_display_pool.snap_curves);
    private readonly Pool<rhino_drag> _drags = rows.Pool<rhino_drag>(rhino_display_pool.drags);
    private readonly Pool<rhino_primitive> _primitives = rows.Pool<rhino_primitive>(rhino_display_pool.primitives);
    private readonly Pool<Guid> _objects = rows.Pool<Guid>(rhino_display_pool.objects);
    private readonly Pool<rhino_inset_layer> _insetLayers = rows.Pool<rhino_inset_layer>(rhino_display_pool.inset_layers);
    private readonly Pool<uint> _insetGeometry = rows.Pool<uint>(rhino_display_pool.inset_geometry);

    private readonly Dictionary<Rail, uint> _railed = rows.Cache<Rail, uint>(ReferenceEqualityComparer.Instance);
    private readonly Dictionary<Seq<LabelPlace>, rhino_range> _placed = rows.Cache<Seq<LabelPlace>, rhino_range>();

    internal rhino_range Motions(Seq<Motion> motions) => _motions.Add(motions, MotionRow);

    internal uint Drag(Drag drag) => _drags.Add(DragRow(drag));

    internal rhino_range DragMotions(uint drag) => _drags.Rows[(int)drag].motions;

    internal rhino_range Enclosed(Seq<(ScalarPoint At, Bound<bool> Flag)> members)
        => _joins.Add(members, member => new rhino_join { when = DisplayPrograms.Whole, component = programs.First(member.Flag) });

    internal rhino_range Primitives(Seq<Primitive> primitives, uint style, uint label, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image)
        => _primitives.Each(primitives, primitive => PrimitiveRows(primitive, style, label, environment, image).Iter(row => _primitives.Add(row)));

    private rhino_motion MotionRow(Motion motion)
        => (motion switch {
            Motion.Translate { By: var by, Plane: var plane, Axes: var axes } => Moved(rhino_motion_kind.translate, by, plane, axes),
            Motion.Rotate { By: var by, Plane: var plane, Axes: var axes } => Moved(rhino_motion_kind.rotate, by, plane, axes),
            Motion.Scale { By: var by, Plane: var plane, Axes: var axes } => Moved(rhino_motion_kind.scale, by, plane, axes),
            Motion.Along { By: var by, Rail: var rail } => new rhino_motion {
                kind = rhino_motion_kind.along,
                plane = Plane.WorldXY,
                components = programs.RangeOf(by),
                rail = Rail(rail),
            },
            Motion.Outward { By: var by, Rail: var rail, Plane: var plane } => new rhino_motion {
                kind = rhino_motion_kind.outward,
                plane = plane,
                axes = Axes.Z.Mask,
                components = programs.RangeOf(by),
                rail = Rail(rail),
            },
        }) with {
            origin = motion.Origin.Match(Some: programs.Lowered, None: () => DisplayPrograms.At(motion.Frame.Origin)),
            spans = programs.Lowered(motion.Spans),
            flags = (motion is Motion.Along { FollowsTangent: true } or Motion.Outward { FollowsTangent: true } ? rhino_motion_flags.follows_tangent : rhino_motion_flags.none)
                | (motion.GripFrame ? rhino_motion_flags.grip_frame : rhino_motion_flags.none),
        };

    private rhino_motion Moved(rhino_motion_kind kind, Bound by, Plane plane, Axes axes) => new() { kind = kind, plane = plane, axes = axes.Mask, components = programs.RangeOf(by) };

    private static rhino_path_flags CurveFlags(Primitive.Path path)
        => (path.Interpolated ? rhino_path_flags.interpolated : rhino_path_flags.none)
            | (path.Closed ? rhino_path_flags.closed : rhino_path_flags.none);

    private uint Rail(Rail rail)
        => DisplayRows.Intern(_railed, rail, key => _rails.Add((key.Shape switch {
            RailShape.Geometry { Curve: var curve } => new rhino_rail { geometry = rows.Geometry(curve) },
            RailShape.Path { Value.Through.Count: < 2 and var count } => rows.Failing(Fault.Of(RhinoReason.Missing, count), default(rhino_rail)),
            RailShape.Path { Value: var path } => new rhino_rail { places = programs.Lowered(path.Through, programs.Lowered), degree = path.Degree, path_flags = CurveFlags(path) },
            RailShape.Circular or RailShape.Stationed => new rhino_rail { geometry = rows.Geometry(key) },
        })
            with {
            from = programs.Lowered(key.From),
            to = programs.Lowered(key.To),
            flags = key.ByLength ? rhino_rail_flags.by_length : rhino_rail_flags.none,
            curve = key.Scaling.Lowered,
        }));

    // --- [DRAGS]

    private rhino_drag DragRow(Drag drag)
        => new() {
            constraint = drag.Guide.LowerConstraint(rows.Geometry),
            draw_bounds = drag.Guide.DrawBounds.IfNone(default(BoundingBox)),
            base_object = drag.Guide.BaseReference,
            @base = programs.Lowered(drag.Base.ToSeq(), programs.Lowered),
            distance = programs.Constant(drag.Distance),
            motions = Motions(drag.Motions),
            joins = _joins.Add(drag.Joins, join => new rhino_join { when = programs.Lowered(join.When), component = programs.First(join.Of) }),
            snap_points = programs.Lowered(drag.SnapPoints, DisplayPrograms.At),
            snap_curves = _snapCurves.Add(drag.SnapCurves, curve => new rhino_snap_curve {
                rail = Rail(curve.Rail),
                extent = curve.Extent.Lowered,
                flags = (rhino_snap_curve_flags)curve.Snaps,
                inference = (rhino_inference_flags)curve.Inference,
            }),
            construction_points = programs.Lowered(drag.ConstructionPoints, DisplayPrograms.At),
            previews = _objects.Add(drag.Previews.AsSpan()),
            pressure = DisplayRows.Indexed(drag.Pressure, programs.First),
            elevator = (int)drag.Guide.Elevator,
            flags = drag.Guide.Flags | (drag.Scrub.IsSome ? rhino_drag_flags.scrub : rhino_drag_flags.none)
                | (drag.GridSnap ? rhino_drag_flags.grid_snap : rhino_drag_flags.none)
                | drag.Ruling.Map(static ruling => ruling.Enabled ? rhino_drag_flags.ruler_snap : rhino_drag_flags.free_ruler).IfNone(rhino_drag_flags.none),
            excluded = drag.Guide.ExcludedObject,
        };

    // --- [PRIMITIVES]

    private Seq<rhino_primitive> PrimitiveRows(Primitive primitive, uint style, uint label, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image)
        => primitive switch {
            Primitive.Geometry { Value: Point point } => [Point(DisplayPrograms.At(point.Location))],
            Primitive.Geometry shape => [new rhino_primitive {
                kind = rhino_primitive_kind.geometry,
                fill = styles.Gradient(shape.Fill, environment),
                data = new() { geometry = new() {
                    geometry = rows.Geometry(shape.Value), texture = shape.Texture.Map(styles.Text).IfNone(default(rhino_range)),
                    display = shape.Display, feature_angle = shape.FeatureAngle,
                    lighting = shape.Material.Map(static material => material.Lit ? rhino_preview_lighting.shaded : rhino_preview_lighting.unlit).IfNone(rhino_preview_lighting.automatic),
                    gloss = shape.Material.Map(static material => (float)material.Gloss).IfNone(0f),
                } },
            }],
            Primitive.Field field => [new rhino_primitive {
                kind = rhino_primitive_kind.field,
                data = new() { field = new() {
                    plane = field.Plane, program = (void*)(nint)field.Program.Handle, scalars = programs.Lowered(field.Scalars),
                    left = field.Bounds.X.T0, bottom = field.Bounds.Y.T0, right = field.Bounds.X.T1, top = field.Bounds.Y.T1,
                } },
            }],
            Primitive.Burst when environment.Choices.Contains(DisplayChoice.LessMotion) => [],
            Primitive.Burst burst => [new rhino_primitive {
                kind = rhino_primitive_kind.burst,
                data = new() { burst = new() { at = programs.Lowered(burst.At), seed = burst.Seed, count = burst.Count, span = burst.Span.TotalSeconds } },
            }],
            Primitive.Inset inset => [new rhino_primitive {
                kind = rhino_primitive_kind.inset,
                data = new() { inset = Framed(inset, environment, image) },
            }],
            Primitive.Painting painting => rows.Failing(Fault.Of(RhinoReason.Missing, painting.View), Seq<rhino_primitive>()),
            Primitive.Built { Identity: var identity } => rows.Failing(Fault.Of(RhinoReason.Missing, identity), Seq<rhino_primitive>()),
            Primitive.Sector sector => [new rhino_primitive {
                kind = rhino_primitive_kind.sector,
                fill = styles.Gradient(sector.Fill, environment),
                hatch_pitch = sector.Hatch.Map(static hatch => hatch.Pitch).IfNone(0d),
                hatch_angle = sector.Hatch.Map(static hatch => hatch.Angle).IfNone(0d),
                data = new() {
                    sector = new() {
                        plane = sector.Plane,
                        origin = sector.Origin.Match(Some: programs.Lowered, None: () => DisplayPrograms.At(sector.Plane.Origin)),
                        inner = programs.Lowered(sector.Inner),
                        outer = programs.Lowered(sector.Outer),
                        from = programs.Lowered(sector.From),
                        to = programs.Lowered(sector.To),
                        start_arrow = sector.Start,
                        end_arrow = sector.End,
                    },
                },
            }],
            Primitive.Path { Through: [] } or Primitive.Samples { Values: [] } => [],
            Primitive.Path { Through: [var at] } => [Point(programs.Lowered(at))],
            Primitive.Path path => [new rhino_primitive {
                kind = rhino_primitive_kind.path,
                fill = styles.Gradient(path.Fill, environment),
                hatch_pitch = path.Hatch.Map(static hatch => hatch.Pitch).IfNone(0d),
                hatch_angle = path.Hatch.Map(static hatch => hatch.Angle).IfNone(0d),
                data = new() {
                    path = new() {
                        places = programs.Lowered(path.Through, programs.Lowered),
                        degree = path.Degree,
                        start_arrow = path.Start,
                        end_arrow = path.End,
                        flags = CurveFlags(path) | (path.ScreenRectangle ? rhino_path_flags.screen_rectangle : rhino_path_flags.none),
                    },
                },
            }],
            Primitive.Samples { Values: [var value], Across: var across, Along: var along }
                => [Point(programs.Lowered(new ScalarPoint(across.From, along.From + (along.To - along.From) * value, 0d)))],
            Primitive.Samples { Values: var values, Across: var across, Along: var along } => [new rhino_primitive {
                kind = rhino_primitive_kind.path,
                data = new() { path = new() { samples = programs.Samples(values),
                    spans = programs.Lowered(Seq(across, along)), degree = 1 } },
            }],
            Primitive.Ruler ruler => [new rhino_primitive { kind = rhino_primitive_kind.ruler,
                fill = styles.Gradient(ruler.Stroke, environment), data = new() { ruler = Ruler(ruler, label) } }],
            Primitive.Shape { Form: var form, Unit: var unit, Sweep: var sweep } => [new rhino_primitive {
                kind = rhino_primitive_kind.shape,
                data = new() {
                    shape = form.Lowered with {
                        unit = unit,
                        sweep = sweep.Map(static held => new rhino_sweep {
                            horizontal = held.Horizontal,
                            vertical = held.Vertical,
                            latitudes = held.Latitudes,
                            longitudes = held.Longitudes,
                            latitude_highlight = held.LatitudeHighlight.IfNone(0),
                            longitude_highlight = held.LongitudeHighlight.IfNone(0),
                        }).IfNone(default(rhino_sweep)),
                    },
                },
            }],
            Primitive.Label held => [Labeled(held, programs.Lowered(held.At), styles[style], environment)],
            Primitive.Image { Of: var of, At: var at, Width: var width, Height: var height } => [new rhino_primitive {
                kind = rhino_primitive_kind.image,
                data = new() { image = new() { image = image(of), at = programs.Lowered(at), width = programs.Lowered(width), height = programs.Lowered(height) } },
            }],
            Primitive.Object { Id: var id } => [new rhino_primitive { kind = rhino_primitive_kind.@object, data = new() { @object = id } }],
            Primitive.Grip { At: var at, Dot: var dot, Direction: var direction } => Seq(Point(programs.Lowered(at)))
                + dot.Map(text => Labeled(new Primitive.Label(text, at), programs.Lowered(at), styles[style], environment)).ToSeq()
                + direction.Map(mark => new rhino_primitive {
                    kind = rhino_primitive_kind.path,
                    data = new() {
                        path = new() {
                            places = programs.Lowered(Seq(at, at + mark.Along * mark.Length.IfNone(1f)), programs.Lowered),
                            degree = 1,
                            start_arrow = mark.OneWay ? DimensionStyle.ArrowType.None : DimensionStyle.ArrowType.SolidTriangle,
                            end_arrow = DimensionStyle.ArrowType.SolidTriangle,
                        },
                    },
                }).ToSeq(),
            CameraPicture picture => rows.Failing(Fault.Of(RhinoReason.Invalid, picture.Identity), Seq<rhino_primitive>()),
        };

    private rhino_inset Framed(Primitive.Inset inset, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image) {
        rhino_inset frame = new() {
            center = programs.Lowered(inset.Center), zoom = programs.Lowered(inset.Zoom), radius = programs.Lowered(inset.Radius), places = programs.Lowered(inset.Places),
            anchor = programs.Lowered(inset.Anchor.ToSeq(), programs.Lowered),
            clip = inset.Clip.Map(outline => 1u + rows.Geometry(outline)).IfNone(0u),
            filter = inset.Filter.Match(Some: filter => filter switch {
                SKFilterMode.Nearest => rhino_inset_filter.nearest,
                SKFilterMode.Linear => rhino_inset_filter.linear,
            }, None: static () => rhino_inset_filter.automatic),
        };
        return inset switch {
            Primitive.Inset.Model model when model.Viewport.Exists(static id => id == Guid.Empty) || model.Mode.Exists(static id => id == Guid.Empty)
                || model.Camera.Oriented.Exists(static plane => !plane.IsValid)
                || model.Sections.Exists(static plane => !plane.IsValid) || model.Objects.Exists(static id => id == Guid.Empty)
                || model.Layers.Exists(static layer => layer.Mode.Exists(static id => id == Guid.Empty) || layer.Objects.Exists(static id => id == Guid.Empty))
                => rows.Failing(Fault.Of(RhinoReason.Invalid, model), frame),
            Primitive.Inset.Model model => frame with {
                viewport = model.Viewport.IfNone(Guid.Empty),
                mode = model.Mode.IfNone(Guid.Empty),
                objects = _objects.Add(model.Objects.AsSpan()),
                geometry = _insetGeometry.Add(model.PreviewGeometry, rows.Geometry),
                camera_axes = programs.Lowered(model.Camera.Oriented.ToSeq().Bind(static plane => Seq((Point3d)plane.XAxis, (Point3d)plane.YAxis)), DisplayPrograms.At),
                layers = _insetLayers.Add(model.Layers.Filter(static layer => !layer.Objects.IsEmpty || !layer.PreviewGeometry.IsEmpty), layer => new rhino_inset_layer {
                    objects = _objects.Add(layer.Objects.AsSpan()),
                    geometry = _insetGeometry.Add(layer.PreviewGeometry, rows.Geometry),
                    mode = layer.Mode.IfNone(Guid.Empty),
                    ink = layer.Ink.Map(ink => styles.Colors(ink, environment, floor: 0d, opaque: true).Shown).IfNone(default(rhino_color)),
                }),
                section = programs.Lowered(model.Sections.Bind(static plane => Seq(plane.Origin, (Point3d)plane.Normal)), DisplayPrograms.At),
                edge = programs.Lowered(model.Camera.Fit.ToSeq(), fit => programs.Lowered(fit.Edge)),
                minimum = model.Camera.Fit.Map(fit => programs.Lowered(fit.Minimum)).IfNone(default(rhino_scalar)),
                image = model.Annotations.Map(image).IfNone(default(rhino_handle)),
                flags = (model.Annotations.IsSome ? rhino_inset_flags.annotations : default)
                    | (model.Selection ? rhino_inset_flags.selection : default),
            },
            Primitive.Inset.Pixels pixels => frame with {
                image = image(pixels.Picture),
                sample = new Vector2d(pixels.Sample.Vector.X, pixels.Sample.Vector.Y),
            },
            Primitive.Inset.Texture texture when (nint)texture.Surface.Handle is 0 => rows.Failing(Fault.Of(RhinoReason.Missing, texture), frame),
            Primitive.Inset.Texture texture when texture.Surface.FramebufferOnly || texture.Surface.StorageMode is MTLStorageMode.Memoryless
                => rows.Failing(Fault.Of(RhinoReason.Unsupported, texture), frame),
            Primitive.Inset.Texture texture => frame with {
                texture = (void*)(nint)texture.Surface.Handle,
                sample = new Vector2d(texture.Sample.Vector.X, texture.Sample.Vector.Y),
                flags = texture.Alpha == AlphaConvention.Associated ? rhino_inset_flags.associated_alpha : default,
            },
        };
    }

    private rhino_primitive Labeled(Primitive.Label label, rhino_place at, WidgetStyle style, StyleEnvironment environment)
        => new() {
            kind = rhino_primitive_kind.label,
            data = new() {
                label = new() {
                    at = at,
                    readout = styles.Readout(label.Readout, style, environment),
                    along = programs.Lowered(label.Along.ToSeq(), static held => DisplayPrograms.At((Point3d)held)),
                    rail = DisplayRows.Indexed(label.Rail, Rail),
                    places = Places(label.Places),
                    most = label.Most,
                    priority = label.Priority,
                    flags = label.Leads ? rhino_label_flags.leads : rhino_label_flags.none,
                },
            },
        };

    private rhino_range Places(Seq<LabelPlace> places)
        => DisplayRows.Intern(_placed, places, key => _labelPlaces.Add(key, static place => new rhino_label_place {
            offset = place.Offset,
            cost = place.Cost, horizontal = place.Horizontal, vertical = place.Vertical,
        }));

    private static rhino_primitive Point(rhino_place at) => new() { kind = rhino_primitive_kind.point, data = new() { point = at } };

    private rhino_ruler Ruler(Primitive.Ruler ruler, uint label) {
        (Scalar from, Scalar to) = ruler.Drawn.IfNone((ruler.Rail.From, ruler.Rail.To));
        (Interval across, double minorWidth, double majorReach, double minorReach) = ruler.Facing is RulerFacing.In { Grid: var grid }
            ? grid.IfNone((Interval.Unset, 0d, 0d, 0d)) : (Interval.Unset, 0d, 0d, 0d);
        (Plane plane, rhino_ruler_flags faces) = ruler.Facing switch {
            RulerFacing.View => (Plane.WorldXY, rhino_ruler_flags.none),
            RulerFacing.Normal => (Plane.WorldXY, rhino_ruler_flags.faces_normal),
            RulerFacing.In { Plane: var held } => (held, rhino_ruler_flags.faces_plane),
        };
        return new() {
            plane = plane,
            drawn_from = programs.Lowered(from),
            drawn_to = programs.Lowered(to),
            graduations = _graduations.Add(ruler.Graduations, graduation => new rhino_graduation {
                step = graduation.Step, marks = programs.Lowered(graduation.Marks), format = styles.Format(graduation.Format),
            }),
            rail = Rail(ruler.Rail),
            label_style = label,
            spacing = ruler.Spacing,
            tick_spacing = ruler.TickSpacing,
            major = ruler.Major,
            medium = ruler.Medium,
            minor = ruler.Minor,
            reach = ruler.Proximity.Map(static near => near.Reach).IfNone(0d),
            length = ruler.Proximity.Map(static near => near.Length).IfNone(0d),
            strength = ruler.Proximity.Map(static near => near.Strength).IfNone(0d),
            across = across,
            minor_width = minorWidth,
            major_reach = majorReach,
            minor_reach = minorReach,
            component = DisplayRows.Indexed(ruler.SnapTo, programs.First),
            flags = faces
                | (ruler.Facing is RulerFacing.In { Grid.IsSome: true } ? rhino_ruler_flags.grid : rhino_ruler_flags.none)
                | ruler.Side.Flags
                | (ruler.Cells ? rhino_ruler_flags.cells : rhino_ruler_flags.none)
                | (ruler.Labeled ? rhino_ruler_flags.labels : rhino_ruler_flags.none)
                | (ruler.AlignedLabels ? rhino_ruler_flags.aligned_labels : rhino_ruler_flags.none)
                | (ruler.SnapTo.IsSome ? rhino_ruler_flags.snaps : rhino_ruler_flags.none)
                | (ruler.Ends ? rhino_ruler_flags.none : rhino_ruler_flags.open),
        };
    }
}
