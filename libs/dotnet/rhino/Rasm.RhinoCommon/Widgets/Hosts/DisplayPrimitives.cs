using System.Collections.Generic;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Hosting;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed unsafe class DisplayPrimitives(DisplayRows rows, DisplayPrograms programs, DisplayStyles styles) {
    private static readonly Seq<(GuidePermits Permit, rhino_drag_flags Flag)> s_permits = [
        (GuidePermits.ObjectSnap, rhino_drag_flags.object_snap), (GuidePermits.Ortho, rhino_drag_flags.ortho), (GuidePermits.TrackingLine, rhino_drag_flags.tracking_line),
        (GuidePermits.From, rhino_drag_flags.from), (GuidePermits.Tab, rhino_drag_flags.tab),
    ];

    private readonly Pool<rhino_graduation> _graduations = rows.Pool<rhino_graduation>(rhino_display_pool.graduations);
    private readonly Pool<rhino_label_place> _labelPlaces = rows.Pool<rhino_label_place>(rhino_display_pool.label_places);
    private readonly Pool<rhino_rail> _rails = rows.Pool<rhino_rail>(rhino_display_pool.rails);
    private readonly Pool<rhino_rail_map> _railMaps = rows.Pool<rhino_rail_map>(rhino_display_pool.rail_maps);
    private readonly Pool<rhino_motion> _motions = rows.Pool<rhino_motion>(rhino_display_pool.motions);
    private readonly Pool<rhino_join> _joins = rows.Pool<rhino_join>(rhino_display_pool.joins);
    private readonly Pool<rhino_snap_curve> _snapCurves = rows.Pool<rhino_snap_curve>(rhino_display_pool.snap_curves);
    private readonly Pool<rhino_drag> _drags = rows.Pool<rhino_drag>(rhino_display_pool.drags);
    private readonly Pool<rhino_primitive> _primitives = rows.Pool<rhino_primitive>(rhino_display_pool.primitives);
    private readonly Pool<Guid> _objects = rows.Pool<Guid>(rhino_display_pool.objects);
    private readonly Pool<rhino_inset_layer> _insetLayers = rows.Pool<rhino_inset_layer>(rhino_display_pool.inset_layers);
    private readonly Pool<uint> _insetGeometry = rows.Pool<uint>(rhino_display_pool.inset_geometry);

    private readonly Dictionary<DisplayPrograms.Located<Track>, uint> _tracks = rows.Cache<DisplayPrograms.Located<Track>, uint>();
    private readonly Dictionary<Seq<LabelPlace>, rhino_range> _placed = rows.Cache<Seq<LabelPlace>, rhino_range>();
    private readonly Dictionary<uint, (Mesh Mesh, GrasshopperDisplayMaterial Material)> _patterns = rows.Cache<uint, (Mesh, GrasshopperDisplayMaterial)>();
    private readonly Dictionary<uint, CameraPicture> _pictures = rows.Cache<uint, CameraPicture>();

    internal LengthUnit Units { private get; set; }

    // --- [PLACEMENT]

    internal rhino_range Motions(Seq<PartMotion> motions)
        => _motions.Add(motions, motion => {
            Plane frame = motion.Frame;
            rhino_range components = programs.RangeOf(motion.By);
            (rhino_motion_kind kind, uint axes, uint rail, bool follows) = motion switch {
                PartMotion.Translate { Axes.Mask: var mask } => (rhino_motion_kind.translate, mask, 0u, false),
                PartMotion.Rotate { Axes.Mask: var mask } => (rhino_motion_kind.rotate, mask, 0u, false),
                PartMotion.Scale { Axes.Mask: var mask } => (rhino_motion_kind.scale, mask, 0u, false),
                PartMotion.Along along => (rhino_motion_kind.along, 0u, Track(along.Track), along.FollowsTangent),
                PartMotion.Outward outward => (rhino_motion_kind.outward, Axes.Z.Mask, Track(outward.Track), outward.FollowsTangent),
            };
            return new rhino_motion {
                kind = kind,
                plane = frame,
                axes = axes,
                components = components,
                rail = rail,
                origin = motion.Origin.Map(programs.Lowered).IfNone(DisplayPrograms.At(frame.Origin)),
                spans = programs.Lowered(motion.Spans),
                flags = (follows ? rhino_motion_flags.follows_tangent : rhino_motion_flags.none)
                    | (motion.GripFrame ? rhino_motion_flags.grip_frame : rhino_motion_flags.none)
                    | (motion.TurnsAboutOrigin ? rhino_motion_flags.about_origin : rhino_motion_flags.none),
            };
        });

    private rhino_curve Curve(Primitive.Path path)
        => new() {
            places = programs.Lowered(path.Through, programs.Lowered),
            degree = int.Max(1, path.Degree),
            flags = (path.Interpolated ? rhino_curve_flags.interpolated : rhino_curve_flags.none) | (path.Closed ? rhino_curve_flags.closed : rhino_curve_flags.none),
        };

    private rhino_range Position(Option<ScalarPoint> point)
        => point.IsSome ? programs.Lowered(point.ToSeq(), programs.Lowered) : default;

    private uint Track(Track track)
        => DisplayRows.Intern(_tracks, new DisplayPrograms.Located<Track>(track, programs.LocationOf), placed => _rails.Add((placed.Value.Shape switch {
            TrackShape.Geometry { Curve: var curve } => new rhino_rail { geometry = rows.Geometry(curve) },
            TrackShape.Path { Value.Through.Count: < 2 and var count } => rows.Failing(Fault.Of(RhinoReason.Missing, count), default(rhino_rail)),
            TrackShape.Path { Value: var path } => new rhino_rail { path = Curve(path) },
            TrackShape.Circular or TrackShape.Stationed => new rhino_rail { geometry = rows.Geometry(placed.Value) },
        })
            with {
            from = programs.Lowered(placed.Value.From),
            to = programs.Lowered(placed.Value.To),
            by_length = placed.Value.ByLength,
            curve = placed.Value.Scaling.Lowered,
            mappings = _railMaps.Add(placed.Value.Mappings, mapping => new rhino_rail_map {
                curve = mapping.Curve.Lowered, domain = mapping.Domain, from = programs.Lowered(mapping.From), to = programs.Lowered(mapping.To),
            }),
        }));

    // --- [DRAGS]

    internal uint Drag(Drag drag)
        => _drags.Add(new rhino_drag {
            guide = drag.Guide.Lowered(rows.Geometry),
            @base = Position(drag.Base),
            distance = programs.Constant(drag.Distance),
            motions = Motions(drag.Motions),
            joins = _joins.Add(drag.Joins, join => new rhino_join { when = programs.Lowered(join.When), component = programs.First(join.Of) }),
            snap_points = programs.Lowered(drag.SnapPoints, DisplayPrograms.At),
            snap_curves = _snapCurves.Add(drag.SnapCurves, curve => new rhino_snap_curve {
                rail = Track(curve.Track),
                extent = (rhino_snap_curve_extent)curve.Extent,
                flags = (rhino_snap_curve_flags)curve.Snaps,
                inference = (rhino_inference_flags)curve.Inference,
            }),
            construction_points = programs.Lowered(drag.ConstructionPoints, DisplayPrograms.At),
            previews = _objects.Add(drag.Previews.AsSpan()),
            pressure = DisplayRows.Indexed(drag.Pressure, programs.First),
            flags = s_permits.Filter(row => drag.Guide.Permits.HasFlag(row.Permit)).Fold(rhino_drag_flags.none, static (flags, row) => flags | row.Flag)
                | (drag.Guide.CurveMarks is CurveSnapMarks.None ? rhino_drag_flags.none : rhino_drag_flags.curve_marks)
                | (drag.Scrub.IsSome ? rhino_drag_flags.scrub : rhino_drag_flags.none)
                | (drag.GridSnap ? rhino_drag_flags.grid_snap : rhino_drag_flags.none)
                | (drag.AcrossViewports ? rhino_drag_flags.portable : rhino_drag_flags.none)
                | drag.Ruling.Map(static ruling => ruling.Enabled ? rhino_drag_flags.ruler_snap : rhino_drag_flags.free_ruler).IfNone(rhino_drag_flags.none),
        });

    internal rhino_range DragMotions(uint drag) => _drags.Rows[(int)drag].motions;

    internal rhino_range Enclosed(Seq<(ScalarPoint At, Bound<bool> Flag)> members)
        => _joins.Add(members, member => new rhino_join { when = DisplayPrograms.Whole, component = programs.First(member.Flag) });

    // --- [PRIMITIVES]

    internal rhino_range Primitives(Seq<Primitive> primitives, uint style, uint label, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image) {
        return _primitives.Each(primitives, primitive => {
            _ = primitive switch {
                Primitive.Geometry { Value: Point point } => At(DisplayPrograms.At(point.Location)),
                Primitive.Geometry shape => Geometry(shape),
                Primitive.Field field => Add(rhino_primitive_kind.field, new() {
                    field = new() {
                        plane = field.Plane, program = (void*)(nint)field.Program.Handle, scalars = programs.Lowered(field.Scalars),
                        left = field.Bounds.X.T0, bottom = field.Bounds.Y.T0, right = field.Bounds.X.T1, top = field.Bounds.Y.T1,
                    }
                }),
                Primitive.Burst when environment.Choices.Contains(DisplayChoice.LessMotion) => unit,
                Primitive.Burst { Count: var count and (0u or > HostNative.rhino_burst_most_points) } => rows.Failing(Fault.Of(RhinoReason.OutOfRange, count), unit),
                Primitive.Burst burst => Add(rhino_primitive_kind.burst, new() {
                    burst = new() {
                        at = programs.Lowered(burst.At), seed = burst.Seed, count = burst.Count, span = burst.Span.TotalSeconds,
                    }
                }),
                Primitive.Inset inset => Add(rhino_primitive_kind.inset, new() { inset = Framed(inset, environment, image) }),
                Primitive.Painting painting => rows.Failing(Fault.Of(RhinoReason.Missing, painting.View), unit),
                Primitive.Built built => rows.Failing(Fault.Of(RhinoReason.Missing, built.Identity), unit),
                Primitive.Sector sector => Add(rhino_primitive_kind.sector, new() {
                    sector = new() {
                        xaxis = sector.Plane.XAxis, yaxis = sector.Plane.YAxis, origin = sector.Origin.Map(programs.Lowered).IfNone(DisplayPrograms.At(sector.Plane.Origin)),
                        inner = programs.Lowered(sector.Inner), outer = programs.Lowered(sector.Outer), from = programs.Lowered(sector.From), to = programs.Lowered(sector.To),
                        start_arrow = sector.Start, end_arrow = sector.End,
                    }
                }, styles.Gradient(sector.Fill, environment), sector.Hatch),
                Primitive.Path { Through: [] } or Primitive.Samples { Values: [] } => unit,
                Primitive.Path { Through: [var at] } => At(programs.Lowered(at)),
                Primitive.Path path => Add(rhino_primitive_kind.path, new() {
                    path = new() {
                        curve = Curve(path), start_arrow = path.Start, end_arrow = path.End, screen_rectangle = path.ScreenRectangle,
                    }
                }, styles.Gradient(path.Fill, environment), path.Hatch),
                Primitive.Samples { Values: [var value], Across: var across, Along: var along }
                    => At(programs.Lowered(new ScalarPoint(across.From, along.From + (along.To - along.From) * value, 0d))),
                Primitive.Samples { Values: var values, Across: var across, Along: var along } => Add(rhino_primitive_kind.path, new() {
                    path = new() {
                        curve = new() { degree = 1 }, samples = programs.Samples(values), spans = programs.Lowered(Seq(across, along)),
                    }
                }),
                Primitive.Ruler ruler => Add(rhino_primitive_kind.ruler, new() { ruler = Ruler(ruler, label) }, styles.Gradient(ruler.Stroke, environment)),
                Primitive.Shape { Form: var form, Unit: var placed, Sweep: var sweep } => Add(rhino_primitive_kind.shape, new() {
                    shape = form.Lowered with {
                        unit = placed,
                        sweep = sweep.Map(static held => new rhino_sweep {
                            horizontal = held.Horizontal,
                            vertical = held.Vertical,
                            latitudes = held.Latitudes,
                            longitudes = held.Longitudes,
                            latitude_highlight = held.LatitudeHighlight.IfNone(0),
                            longitude_highlight = held.LongitudeHighlight.IfNone(0),
                        }).IfNone(default(rhino_sweep)),
                    }
                }),
                Primitive.Label held => Label(held, programs.Lowered(held.At)),
                Primitive.Image { Of: var of, At: var at, Width: var width, Height: var height } => Add(rhino_primitive_kind.image, new() {
                    image = new() {
                        image = image(of), at = programs.Lowered(at), width = programs.Lowered(width), height = programs.Lowered(height),
                    }
                }),
                Primitive.Object { Id: var id } => Add(rhino_primitive_kind.@object, new() { @object = id }),
                Primitive.Grip { Dot.IsNone: true, Direction.IsNone: true } grip => At(programs.Lowered(grip.At)),
                Primitive.Grip grip => Grip(grip),
                CameraPicture picture => picture.ActiveIn(None) ? Pictured(picture) : unit,
            };
        });

        Unit Geometry(Primitive.Geometry shape) {
            Option<(Mesh, GrasshopperDisplayMaterial)> pattern = shape is { Value: Mesh mesh, Display: rhino_geometry_display.faces }
                ? shape.Pattern.Map(material => (mesh, material)) : None;
            (rhino_preview_lighting lighting, float gloss) = shape.Material.Map(static material =>
                (material.Lit ? rhino_preview_lighting.shaded : rhino_preview_lighting.unlit, (float)material.Gloss)).IfNone((rhino_preview_lighting.automatic, 0f));
            uint index = _primitives.Add(new rhino_primitive {
                kind = rhino_primitive_kind.geometry, fill = styles.Gradient(shape.Fill, environment),
                data = new() {
                    geometry = new() {
                        geometry = rows.Geometry(shape.Value), texture = shape.Texture.Map(styles.Text).IfNone(default(rhino_range)),
                        display = shape.Display, feature_angle = shape.FeatureAngle, lighting = lighting, gloss = gloss,
                        pattern = pattern.IsSome,
                    }
                },
            });
            return pattern.Iter(pair => _patterns.Add(index, pair));
        }

        Unit At(rhino_place point) => Add(rhino_primitive_kind.point, new() { point = point });

        Unit Label(Primitive.Label held, rhino_place at) => Add(rhino_primitive_kind.label, new() {
            label = new() {
                at = at,
                readout = styles.Readout(held.Readout, styles[style], environment),
                along = held.Along.IsSome ? programs.Lowered(held.Along.ToSeq(), static along => DisplayPrograms.At((Point3d)along)) : default,
                rail = DisplayRows.Indexed(held.Track, Track),
                places = Places(held.Places),
                most = held.Most,
                priority = held.Priority,
                leads = held.Leads,
            }
        });

        Unit Grip(Primitive.Grip grip) {
            rhino_place at = programs.Lowered(grip.At);
            _ = grip.Direction.ForAll(static mark => mark.PointShown) ? At(at) : unit;
            grip.Dot.Iter(text => Label(new Primitive.Label(text, grip.At), at));
            return grip.Direction.Iter(mark => Add(rhino_primitive_kind.path, new() {
                path = new() {
                    curve = new() { places = programs.Lowered(Seq(at, programs.Lowered(grip.At + mark.Along * mark.Length.IfNone(1f))), static point => point), degree = 1 },
                    start_arrow = mark.OneWay ? DimensionStyle.ArrowType.None : DimensionStyle.ArrowType.SolidTriangle,
                    end_arrow = DimensionStyle.ArrowType.SolidTriangle,
                }
            }));
        }

        Unit Pictured(CameraPicture picture) {
            CameraView camera = picture.Camera.In(Units);
            Rectangle3d sheet = camera.Sheet;
            UnitRect crop = picture.Clip.IfNone(UnitRect.Unit);
            (Vector2 from, Vector2 to) = picture.Side.Map(static edge => (edge.From.Vector, edge.To.Vector)).IfNone((Vector2.Zero, Vector2.Zero));
            PictureProjection.Worn? worn = picture.Projection as PictureProjection.Worn;
            return fun(() => _pictures.Add(_primitives.Add(new rhino_primitive {
                kind = rhino_primitive_kind.picture,
                data = new() {
                    picture = new() {
                        camera = camera.Pose.Frame, across = sheet.X, up = sheet.Y, depth = camera.TargetDepth,
                        crop_across = new Interval((float)crop.Low.X, (float)crop.High.X), crop_down = new Interval((float)crop.Low.Y, (float)crop.High.Y),
                        edge_from = new Vector2d(from.X, from.Y), edge_to = new Vector2d(to.X, to.Y),
                        width = (uint)camera.Pixels.Width, height = (uint)camera.Pixels.Height,
                        columns = (uint)(worn?.GridWidth ?? 1), rows = (uint)(worn?.GridHeight ?? 1), largest_jump = worn?.JumpThreshold ?? 0d,
                        opacity = picture.Opacity, fallback_opacity = worn?.FallbackOpacity ?? 1f,
                        projection = picture.Projection switch {
                            PictureProjection.Matched => rhino_picture_projection.matched,
                            PictureProjection.Screen => rhino_picture_projection.screen,
                            PictureProjection.Standing => rhino_picture_projection.standing,
                            PictureProjection.Worn => rhino_picture_projection.worn,
                        },
                        parallel = camera.Pose.Lens is CameraLens.Parallel, snaps_to_pixels = picture is { SnapCropToPixels: true, FrameGroup.IsNone: true },
                    }
                },
            }), picture))();
        }

        Unit Add(rhino_primitive_kind kind, rhino_primitive_data data, rhino_range fill = default, Option<(double Pitch, double Angle)> hatch = default) {
            (double pitch, double angle) = hatch.IfNone((0d, 0d));
            return ignore(_primitives.Add(new rhino_primitive { kind = kind, data = data, fill = fill, hatch_pitch = pitch, hatch_angle = angle }));
        }
    }

    internal Option<(Mesh Mesh, GrasshopperDisplayMaterial Material)> Pattern(uint primitive)
        => _patterns.TryGetValue(primitive, out (Mesh Mesh, GrasshopperDisplayMaterial Material) pattern) ? Some(pattern) : None;

    internal Option<CameraPicture> Picture(uint primitive) => _pictures.TryGetValue(primitive, out CameraPicture? picture) ? Some(picture) : None;

    private rhino_inset Framed(Primitive.Inset inset, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image) {
        rhino_inset frame = new() {
            center = programs.Lowered(inset.Center), zoom = programs.Lowered(inset.Zoom), radius = programs.Lowered(inset.Radius), places = Places(inset.Places),
            anchor = Position(inset.Anchor),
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
            Primitive.Inset.Model { Camera.Fit: var fitted } model => frame with {
                source = rhino_inset_source.model,
                data = new() {
                    model = new() {
                        viewport = model.Viewport.IfNone(Guid.Empty),
                        mode = model.Mode.IfNone(Guid.Empty),
                        objects = _objects.Add(model.Objects.AsSpan()),
                        geometry = _insetGeometry.Add(model.PreviewGeometry, rows.Geometry),
                        camera_axes = model.Camera.Oriented.Map(plane => programs.Lowered(Seq((Point3d)plane.XAxis, (Point3d)plane.YAxis), DisplayPrograms.At)).IfNone(default(rhino_range)),
                        layers = _insetLayers.Add(model.Layers.Filter(static layer => !layer.Objects.IsEmpty || !layer.PreviewGeometry.IsEmpty), layer => new rhino_inset_layer {
                            objects = _objects.Add(layer.Objects.AsSpan()),
                            geometry = _insetGeometry.Add(layer.PreviewGeometry, rows.Geometry),
                            mode = layer.Mode.IfNone(Guid.Empty),
                            ink = layer.Ink.Map(ink => styles.Colors(ink, environment, floor: 0d, opaque: true).Shown).IfNone(default(rhino_color)),
                        }),
                        section = programs.Lowered(model.Sections.Bind(static plane => Seq(plane.Origin, (Point3d)plane.Normal)), DisplayPrograms.At),
                        edge = Position(fitted.Map(static fit => fit.Edge)),
                        minimum = fitted.Map(fit => programs.Lowered(fit.Minimum)).IfNone(default(rhino_scalar)),
                        annotations = model.Annotations.Map(image).IfNone(default(rhino_handle)),
                        selection = model.Selection,
                    }
                },
            },
            Primitive.Inset.Pixels pixels => frame with {
                source = rhino_inset_source.drawing,
                data = new() { drawing = new() { drawing = image(pixels.Picture), sample = new Vector2d(pixels.Sample.Vector.X, pixels.Sample.Vector.Y) } },
            },
            Primitive.Inset.Texture texture when (nint)texture.Surface.Handle is 0 => rows.Failing(Fault.Of(RhinoReason.Missing, texture), frame),
            Primitive.Inset.Texture texture when texture.Surface.FramebufferOnly || texture.Surface.StorageMode is MTLStorageMode.Memoryless
                => rows.Failing(Fault.Of(RhinoReason.Unsupported, texture), frame),
            Primitive.Inset.Texture texture => frame with {
                source = rhino_inset_source.texture,
                data = new() {
                    texture = new() {
                        texture = (void*)(nint)texture.Surface.Handle, sample = new Vector2d(texture.Sample.Vector.X, texture.Sample.Vector.Y),
                        associated_alpha = texture.Alpha is SKAlphaType.Premul,
                    }
                },
            },
        };
    }

    private rhino_range Places(Seq<LabelPlace> places)
        => DisplayRows.Intern(_placed, places, key => _labelPlaces.Add(key, static place => new rhino_label_place {
            offset = place.Offset,
            cost = place.Cost, horizontal = place.Horizontal, vertical = place.Vertical,
        }));

    private rhino_ruler Ruler(Primitive.Ruler ruler, uint label) {
        (Scalar from, Scalar to) = ruler.Drawn.IfNone(() => ruler.Track.Domain);
        (double reach, double length, double strength) = ruler.Proximity.IfNone((0d, 0d, 0d));
        (Plane plane, rhino_ruler_flags faces, Option<(Interval, double, double, double)> grid) = ruler.Facing switch {
            RulerFacing.View => (Plane.WorldXY, rhino_ruler_flags.none, None),
            RulerFacing.Normal => (Plane.WorldXY, rhino_ruler_flags.faces_normal, None),
            RulerFacing.In { Plane: var held, Grid: var lines } => (held, rhino_ruler_flags.faces_plane, lines),
        };
        (Interval across, double minorWidth, double majorReach, double minorReach) = grid.IfNone((Interval.Unset, 0d, 0d, 0d));
        return new() {
            plane = plane,
            drawn_from = programs.Lowered(from),
            drawn_to = programs.Lowered(to),
            graduations = _graduations.Add(ruler.Graduations, graduation => new rhino_graduation {
                step = graduation.Step, marks = programs.Lowered(graduation.Marks), format = styles.Format(graduation.Format),
            }),
            rail = Track(ruler.Track),
            label_style = label,
            spacing = ruler.Spacing,
            tick_spacing = ruler.TickSpacing,
            major = ruler.Major,
            medium = ruler.Medium,
            minor = ruler.Minor,
            reach = reach,
            length = length,
            strength = strength,
            across = across,
            minor_width = minorWidth,
            major_reach = majorReach,
            minor_reach = minorReach,
            component = DisplayRows.Indexed(ruler.SnapTo, programs.First),
            flags = faces
                | ruler.Side.Flags
                | (ruler.Cells ? rhino_ruler_flags.cells : rhino_ruler_flags.none)
                | (ruler.Labeled ? rhino_ruler_flags.labels : rhino_ruler_flags.none)
                | (ruler.AlignedLabels ? rhino_ruler_flags.aligned_labels : rhino_ruler_flags.none)
                | (ruler.Ends ? rhino_ruler_flags.none : rhino_ruler_flags.open),
        };
    }
}
