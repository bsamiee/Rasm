using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Media;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Pool(rhino_display_pool kind) {
    public rhino_display_pool Kind { get; } = kind;

    public abstract rhino_span Native { get; }

    public abstract void Clear();

    public abstract bool Same(Pool other);

    public static bool Equal<T>(in T left, in T right) where T : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in left)).SequenceEqual(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in right)));
}

internal sealed class Pool<T>(rhino_display_pool kind) : Pool(kind) where T : unmanaged {

    // --- [STORAGE]

    private T[] _rows = [];
    private int _count;

    public ReadOnlySpan<T> Rows => _rows.AsSpan(0, _count);

    public ReadOnlyMemory<T> Held => _rows.AsMemory(0, _count);

    public override unsafe rhino_span Native => new() { data = _count is 0 ? null : (void*)Marshal.UnsafeAddrOfPinnedArrayElement(_rows, 0), count = (nuint)_count };

    private Span<T> Free(int count) {
        _rows = checked(_count + count) <= _rows.Length ? _rows : Grown(_count + count);
        return _rows.AsSpan(_count, count);
    }

    private T[] Grown(int needed) {
        T[] grown = GC.AllocateUninitializedArray<T>((int)System.Numerics.BitOperations.RoundUpToPowerOf2((uint)needed), pinned: true);
        Rows.CopyTo(grown);
        return grown;
    }

    public override void Clear() => _count = 0;

    public override bool Same(Pool other) => other is Pool<T> held && MemoryMarshal.AsBytes(Rows).SequenceEqual(MemoryMarshal.AsBytes(held.Rows));

    // --- [ROWS]

    public uint Add(T row) {
        MemoryMarshal.GetReference(Free(1)) = row;
        return (uint)_count++;
    }

    public rhino_range Add(ReadOnlySpan<T> added) {
        added.CopyTo(Free(added.Length));
        _count += added.Length;
        return new() { first = (uint)(_count - added.Length), count = (uint)added.Length };
    }

    public rhino_range Rewritten(ReadOnlySpan<T> rows) {
        Clear();
        return Add(rows);
    }

    public rhino_range Add<TSource>(Seq<TSource> sources, Func<TSource, T> row) => Each(sources, source => Add(row(source)));

    public rhino_range Each<TSource>(Seq<TSource> sources, Action<TSource> add) {
        uint first = (uint)_count;
        sources.Iter(add);
        return new() { first = first, count = (uint)_count - first };
    }

    public void Add<TState>(int count, Action<TState, Span<T>> write, TState state) {
        Span<T> target = Free(count);
        target.Clear();
        write(state, target);
        _count += count;
    }
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class DisplayList {

    // --- [POOLS]

    private readonly Pool<rhino_component> _components = new(rhino_display_pool.components);
    private readonly Pool<rhino_landmark> _landmarks = new(rhino_display_pool.landmarks);
    private readonly Pool<double> _values = new(rhino_display_pool.values);
    private readonly Pool<rhino_operation> _operations = new(rhino_display_pool.operations);
    private readonly Pool<rhino_scalar> _scalars = new(rhino_display_pool.scalars);
    private readonly Pool<rhino_piece> _pieces = new(rhino_display_pool.pieces);
    private readonly Pool<rhino_format> _formats = new(rhino_display_pool.formats);
    private readonly Pool<rhino_graduation> _graduations = new(rhino_display_pool.graduations);
    private readonly Pool<rhino_stop> _stops = new(rhino_display_pool.stops);
    private readonly Pool<rhino_gradient> _gradients = new(rhino_display_pool.gradients);
    private readonly Pool<rhino_style> _styles = new(rhino_display_pool.styles);
    private readonly Pool<rhino_font> _fonts = new(rhino_display_pool.fonts);
    private readonly Pool<rhino_readout_run> _readoutRuns = new(rhino_display_pool.readout_runs);
    private readonly Pool<rhino_label_place> _labelPlaces = new(rhino_display_pool.label_places);
    private readonly Pool<rhino_rail> _rails = new(rhino_display_pool.rails);
    private readonly Pool<rhino_motion> _motions = new(rhino_display_pool.motions);
    private readonly Pool<rhino_join> _joins = new(rhino_display_pool.joins);
    private readonly Pool<rhino_snap_curve> _snapCurves = new(rhino_display_pool.snap_curves);
    private readonly Pool<rhino_drag> _drags = new(rhino_display_pool.drags);
    private readonly Pool<rhino_primitive> _primitives = new(rhino_display_pool.primitives);
    private readonly Pool<rhino_part> _parts = new(rhino_display_pool.parts);
    private readonly Pool<Guid> _objects = new(rhino_display_pool.objects);
    private readonly Pool<rhino_inset_layer> _insetLayers = new(rhino_display_pool.inset_layers);
    private readonly Pool<uint> _insetGeometry = new(rhino_display_pool.inset_geometry);
    private readonly Pool<rhino_range> _texts = new(rhino_display_pool.texts);
    private readonly Pool<char> _characters = new(rhino_display_pool.characters);
    private readonly Pool<nint> _geometries = new(rhino_display_pool.geometries);

    public DisplayList() {
        Shapes = [_components, _landmarks, _operations, _scalars, _pieces, _formats, _graduations,
            _stops, _gradients, _styles, _fonts, _readoutRuns, _labelPlaces, _rails, _motions, _joins,
            _snapCurves, _drags, _primitives, _parts, _objects, _texts, _characters, _insetLayers, _insetGeometry];
        All = [.. Shapes.Append(_values).Append(_geometries).OrderBy(static pool => pool.Kind)];
    }

    private Pool[] Shapes { get; }

    private Pool[] All { get; }

    // --- [STATE]

    private static readonly rhino_scalar s_whole = new() { constant = 1d };

    private readonly OrderedDictionary<Key, (Bound Bound, uint First, BoundComponents Codec)> _bounds = [];
    private readonly OrderedDictionary<StateEdit, uint> _edits = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<Scalar, rhino_scalar> _programs = [with(ReferenceEqualityComparer.Instance)];
    private readonly List<(WidgetPart Part, uint Style, uint Readout, uint Label, uint Candidate)> _laid = [];
    private readonly Dictionary<object, uint> _indices = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<(WidgetStyleSheet Sheet, WidgetStyle Own, WidgetRole Role, Option<uint> Series), WidgetStyle> _requests = [];
    private readonly OrderedDictionary<CommonObject, (nint Pointer, Option<uint> Crc, Option<RailShape> Rail)> _crossings = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<string, rhino_range> _strings = [with(StringComparer.Ordinal)];
    private readonly Dictionary<ReadoutFormat, uint> _formatted = [];
    private readonly Dictionary<Rail, uint> _railed = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<Seq<LabelPlace>, rhino_range> _placed = [];
    private readonly Dictionary<(string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch), uint> _fonted = [];
    private readonly List<Error> _faults = [];
    private HashMap<(Key Pane, Key Control), SKRect> _controls;
    private rhino_display_list _header;
    private DimensionStyle.AngleDisplayFormat _angles;
    private CultureInfo _culture = CultureInfo.InvariantCulture;

    public rhino_transition Transition { get; private set; }

    public Seq<(Bound Bound, uint First, BoundComponents Codec)> Bounds => toSeq(_bounds.Values);

    public ReadOnlyMemory<double> Values => _values.Held;

    internal HashMap<Key, Point3d> Targets { get; private set; }

    internal Option<Key> Hovered(uint part)
        => part < _laid.Count ? _laid[(int)part].Part.HoverKey : None;

    internal Fin<double> Scrubbed(uint index, Point3d motion, Option<Rasm.Presentation.Styling.SolvedTheme> theme)
        => index < _laid.Count && _laid[(int)index].Part.Input is PartInput.Hold hold
            ? hold.Drag.Scrubbed(motion, theme)
            : Fault.Of(RhinoReason.OutOfRange, index);

    internal Option<ObjectType> Receivers(StateEdit edit)
        => toSeq(_laid)
            .Choose(static row => Optional(row.Part.Input as PartInput.Carry)).Find(carry => ReferenceEquals(carry.Drop, edit)).Map(static carry => carry.Onto);

    public Option<StateEdit> Edit(uint index) => index < _edits.Count ? Some(_edits.GetAt((int)index).Key) : None;

    // --- [LOWERING]

    public Fin<Unit> Lowered(Widget widget, WidgetPresence presence, WidgetHost host, rhino_presence_flags stated, StyleEnvironment environment, RhinoDoc doc,
        HashMap<(Key Pane, Key Control), SKRect> controls, Func<DisplayImage, rhino_handle> image) {
        _controls = controls;
        _angles = doc.DimStyles.Current.AngleFormat;
        _culture = environment.Culture;
        Targets = widget.Targets(ScalarScope.Still);
        Lay(widget, WidgetStyleSheet.Base.Combine(widget.StyleSheet).Combine(presence.StyleSheet));
        Write(widget, presence, host, stated, environment, image);
        return _faults.Count is 0 ? unit : Error.Many(toSeq(_faults));
    }

    private T Settled<T>(Fin<T> outcome) where T : struct
        => outcome.IfFail(error => Failing(error, default(T)));

    private uint First(Bound bound) => Run(bound).first;

    private rhino_range Run(Bound bound)
        => Settled<rhino_range>(_bounds.TryGetValue(bound.Key, out (Bound Bound, uint First, BoundComponents Codec) held)
            ? new rhino_range { first = held.First, count = (uint)held.Codec.Count }
            : BoundComponents.For(bound).Map(codec => {
                rhino_range added = _values.Add(codec.Values(bound).AsSpan());
                _bounds[bound.Key] = (bound, added.first, codec);
                return added;
            }));

    private uint Edited(StateEdit edit) => _edits.TryGetValue(edit, out uint at) ? at : _edits[edit] = (uint)_edits.Count;

    public rhino_scalar Lowered(Scalar scalar)
        => scalar is Scalar.Constant { Amount: var constant } ? new() { constant = constant }
        : _programs.TryGetValue(scalar, out rhino_scalar held) ? held
        : _programs[scalar] = Program((uint)_operations.Rows.Length, scalar);

    private rhino_scalar Program(uint first, Scalar scalar) => new() { program = new() { first = first, count = Emit(scalar) - first } };

    public rhino_place Lowered(ScalarPoint place) => new() { x = Lowered(place.X), y = Lowered(place.Y), z = Lowered(place.Z) };

    private static rhino_place At(Point3d at) => new() { x = new() { constant = at.X }, y = new() { constant = at.Y }, z = new() { constant = at.Z } };

    public rhino_range Lowered(string text)
        => text.Length is 0 ? default
        : _strings.TryGetValue(text, out rhino_range held) ? held
        : _strings[text] = _characters.Add(text.AsSpan());

    private uint Lowered((string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch) font)
        => _fonted.TryGetValue(font, out uint at) ? at
        : _fonted[font] = _fonts.Add(new rhino_font { family = Lowered(font.Family), weight = font.Weight, style = font.Slant, stretch = font.Stretch });

    private rhino_range Lowered(Seq<Scalar> run) => _scalars.Add(run, Lowered);

    private rhino_range Lowered<T>(Seq<T> sources, Func<T, rhino_place> place)
        => _scalars.Each(sources, source => {
            rhino_place at = place(source);
            _scalars.Add(MemoryMarshal.Cast<rhino_place, rhino_scalar>(new ReadOnlySpan<rhino_place>(in at)));
        });

    private rhino_range Lowered(Seq<(Scalar From, Scalar To)> spans)
        => _scalars.Each(spans, span => {
            _scalars.Add(Lowered(span.From));
            _scalars.Add(Lowered(span.To));
        });

    private uint Emit(Scalar scalar)
        => 1u + scalar switch {
            Scalar.Constant { Amount: var value } => _operations.Add(new rhino_operation { kind = rhino_operation_kind.constant, constant = value }),
            Scalar.Read { Of: var bound, Component: var component, Kind: var kind } =>
                _operations.Add(new rhino_operation { kind = kind, component = First(bound) + (uint)component }),
            Scalar.Pane pane => _operations.Add(_controls.Find((pane.Owner, pane.Control)).Map(box => new rhino_operation {
                kind = rhino_operation_kind.screen, axis = (uint)pane.Axis, constant = box.Left + box.Width * (float)pane.At.X, ordinate = box.Top + box.Height * (float)pane.At.Y,
            }).IfNone(new rhino_operation { kind = rhino_operation_kind.constant, constant = Point3d.Unset.X })),
            Scalar.ViewportPoint point => _operations.Add(new rhino_operation {
                kind = rhino_operation_kind.viewport_point, axis = (uint)point.Axis, constant = (float)(point.Axis is 0 ? point.At.X : point.At.Y),
            }),
            Scalar.Placed { Of: var part, Axis: var axis } =>
                _operations.Add(new rhino_operation { kind = rhino_operation_kind.placed, component = Index(part), axis = (uint)axis }),
            Scalar.Projected { Of: var part, Axis: var axis } =>
                _operations.Add(new rhino_operation { kind = rhino_operation_kind.projected, component = Index(part), axis = (uint)axis }),
            Scalar.Proximity { Of: var part, At: var at } => _operations.Add(new rhino_operation {
                second = at.Map(point => (uint)Seq(point.X, point.Y, point.Z).Map(Emit).Strict().Count).IfNone(0u),
                kind = rhino_operation_kind.proximity, component = Index(part),
            }),
            Scalar.PointAt { Of: var part } => _operations.Add(new rhino_operation { kind = rhino_operation_kind.point_at, component = Index(part) }),
            Scalar.State { Of: var part, Test: var test } => _operations.Add(new rhino_operation {
                kind = rhino_operation_kind.state, component = Index(part), second = test.Map(static state => 1u + (uint)state.Lowered).IfNone(0u),
            }),
            Scalar.StateWeight { Of: var part, States: var states } => _operations.Add(new rhino_operation {
                kind = rhino_operation_kind.state_weight, component = Index(part), second = states.Fold(0u, static (mask, state) => mask | (1u << (int)state.Lowered)),
            }),
            Scalar.Seen { Of: var part } => _operations.Add(new rhino_operation { kind = rhino_operation_kind.seen, component = Index(part) }),
            Scalar.Taken { First: var first, Second: var second } =>
                _operations.Add(new rhino_operation { kind = rhino_operation_kind.taken, component = Index(first), second = Index(second) }),
            Scalar.Applied { Operation: var operation, Left: var left, Right: var right } => Emitted(Emit(left), Emit(right), operation),
            Scalar.Uniform { Kind: var kind, Modifiers: var modifiers } => _operations.Add(new rhino_operation { kind = kind, component = Scalar.Masked(modifiers) }),
        };

    private uint Emitted(uint _, uint __, rhino_operation_kind operation) => _operations.Add(new rhino_operation { kind = operation });

    private uint Index(WidgetPart part) => _indices.TryGetValue(part.Identity, out uint at) ? at : Settled(Fin.Fail<uint>(Fault.Of(RhinoReason.Missing, typeof(WidgetPart))));

    // --- [LAYING]

    private void Lay(Widget widget, WidgetStyleSheet sheet)
        => widget.Parts.Bind(part => {
            Seq<Primitive> visible = part.Primitives.Filter(static primitive => primitive is not CameraPicture);
            Seq<Primitive> sheets = part.Input is not PartInput.Passive || part.Tooltip.IsSome
                ? part.Primitives.Choose(static primitive => Optional(primitive as CameraPicture))
                    .Map(static picture => picture.Outline).Filter(static corners => corners.Count >= 3)
                    .Map(static corners => (Primitive)new Primitive.Path(corners.Map(static point => (ScalarPoint)point)) { Closed = true })
                : [];
            return (visible.IsEmpty && part.Primitives.Count is not 0 ? Seq<(WidgetPart Part, WidgetStyleSheet Styles)>()
                : Seq((Part: part with { Primitives = visible }, Styles: sheet)))
                + (sheets.IsEmpty ? [] : Seq((Part: part with {
                    Primitives = sheets,
                    Identity = visible.IsEmpty ? part.Identity : new object(),
                    Style = new WidgetStyle {
                        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0d),
                        Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0d),
                        Halo = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0d),
                        Opacity = Some<Scalar>(1d),
                        HaloWidth = 0d,
                        Width = Some<Scalar>(0d),
                        Reveal = WidgetReveal.Always,
                    },
                }, Styles: WidgetStyleSheet.Empty)));
        }).Iter(entry => {
            (WidgetPart part, WidgetStyleSheet styles) = entry;
            uint at = (uint)_laid.Count;
            uint style = Requested(styles, part.Role, part.Series, Styled(part, styles));
            _indices.TryAdd(part.Identity, at);
            _laid.Add((
                part,
                style,
                part.Readout.IsSome
                    ? Requested(sheet, WidgetRole.Readout, part.Series, (part.Input is PartInput.Hold ? Handles.Engaged : WidgetStyle.Empty).Combine(part.ReadoutStyle)) : style,
                part.Primitives.Exists(static primitive => primitive is Primitive.Ruler) ? Requested(sheet, WidgetRole.TickLabel, part.Series, WidgetStyle.Empty) : style,
                part.Input is PartInput.Carry ? Requested(sheet, WidgetRole.Candidate, part.Series, WidgetStyle.Empty) : style));
        });

    private static WidgetStyle Styled(WidgetPart part, WidgetStyleSheet sheet) {
        WidgetStyle own = part.Primitives.Choose(static primitive => Optional(primitive as Primitive.Grip)).Head.Map(grip => part.Style.Combine(new WidgetStyle {
            Point = grip.Point,
            PointRotation = Conversions.Present(grip.Rotation is not 0d && double.IsFinite(grip.Rotation), (float)grip.Rotation),
            Extent = grip.Radius.Map(static radius => (Scalar)(2d * radius)),
            Width = grip.Stroke.Map(static stroke => (Scalar)stroke),
        })).IfNone(part.Style);
        return part.Primitives.Find(static primitive => primitive is Primitive.Inset.Model).Map(_ => {
            WidgetStyle role = sheet[part.Role, part.Series];
            WidgetStyle scale = sheet[WidgetRole.TickLabel, part.Series];
            return own with {
                Face = own.Face | role.Face | scale.Face,
                FontSize = own.FontSize | role.FontSize | scale.FontSize,
                Weight = own.Weight | role.Weight | scale.Weight,
                Ink = own.Ink | role.Ink | scale.Ink,
            };
        }).IfNone(own);
    }

    private uint Requested(WidgetStyleSheet sheet, WidgetRole role, Option<uint> series, WidgetStyle own) {
        int at = _requests.IndexOf((sheet, own, role, series));
        _ = at >= 0 || _requests.TryAdd((sheet, own, role, series), sheet[role, series].Combine(own));
        return (uint)(at >= 0 ? at : _requests.Count - 1);
    }

    // --- [ROWS]

    private void Write(Widget widget, WidgetPresence presence, WidgetHost host,
        rhino_presence_flags stated, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image) {
        _parts.Add(toSeq(_laid), laid => Lowered(laid, environment, image) with {
            flags = (laid.Part.Enabled ? rhino_part_flags.none : rhino_part_flags.disabled)
                | (!widget.Menus.IsEmpty && (laid.Part.Role == WidgetRole.Tile || laid.Part is { Input: PartInput.Passive, Click.IsSome: true })
                    ? rhino_part_flags.menu : rhino_part_flags.none)
                | (laid.Part.Input is PartInput.Hold { Transverse.IsSome: true } ? rhino_part_flags.transverse : rhino_part_flags.none),
        });
        (rhino_style Shown, rhino_style Alternate)[] styles = [.. _requests.Values.Select(request => Style(request, environment))];
        _styles.Add(System.Array.ConvertAll(styles, static style => style.Shown));
        uint alternated = System.Array.TrueForAll(styles, static style => Pool.Equal(in style.Shown, in style.Alternate)) ? 0u
            : _styles.Add(System.Array.ConvertAll(styles, static style => style.Alternate)).first;
        rhino_range framed = widget.Frame.Map(Run).IfNone(default(rhino_range));
        _components.Add(toSeq(_bounds.Values).Bind(held => Listed(held.Codec.Rows(held.Bound))), row => new rhino_component {
            range = row.Range,
            soft = row.Soft,
            increment = row.Scale.Step,
            origin = row.Scale.Origin,
            whole = row.Scale.Whole.IfNone(0d),
            rest = Indexed(row.Resting, rest => _scalars.Add(new rhino_scalar { constant = rest })),
            landmarks = _landmarks.Add(row.Scale.Landmarks, mark => new rhino_landmark { at = mark.At, name = Lowered(mark.Title) }),
            low_refusal = Lowered(row.Scale.Low),
            high_refusal = Lowered(row.Scale.High),
            format = Lowered(row.Format),
            flags = (row.Settable ? rhino_component_flags.none : rhino_component_flags.locked) | (row.Scale.Signed ? rhino_component_flags.mirrored : rhino_component_flags.none),
            curve = row.Scale.Curve.Lowered,
        });
        _header = new rhino_display_list {
            scale = double.Max(presence.Scale, 0.25d),
            singular = host.Named.Map(name => Lowered(name.Singular)).IfNone(default(rhino_range)),
            plural = host.Named.Map(name => Lowered(name.Plural)).IfNone(default(rhino_range)),
            frame = framed,
            presence = stated
                | (presence.Visible ? rhino_presence_flags.none : rhino_presence_flags.hidden)
                | (presence.Enabled ? rhino_presence_flags.none : rhino_presence_flags.disabled)
                | (presence.Waits ? rhino_presence_flags.waits : rhino_presence_flags.none)
                | (environment.Dark ? rhino_presence_flags.dark : rhino_presence_flags.none)
                | (widget.Output ? rhino_presence_flags.output : rhino_presence_flags.none),
            alternate = alternated,
        };
        Transition = Settled(Motion.Timed(WidgetStyleSheet.ValueTransition, environment.Choices.Contains(DisplayChoice.LessMotion)));
    }

    private Seq<T> Listed<T>(Fin<Seq<T>> outcome) => outcome.IfFail(error => Failing(error, Seq<T>()));

    private T Failing<T>(Error error, T fallback) {
        _faults.Add(error);
        return fallback;
    }

    private static rhino_range Indexed<T>(Option<T> held, Func<T, uint> first) => held.Map(value => new rhino_range { first = first(value), count = 1u }).IfNone(default(rhino_range));

    // --- [FORMATS]

    private rhino_range Lowered(Limit limit) => limit.Refusal.Map(static reason => reason.Message).Map(Lowered).IfNone(default(rhino_range));

    private uint Lowered(ReadoutFormat format)
        => _formatted.TryGetValue(format, out uint at) ? at
        : _formatted[format] = _formats.Add(format switch {
            ReadoutFormat.Measured { Notation: Notation.Number { Decimals: var places, Suffix: var suffix } }
                => new rhino_format { kind = rhino_format_kind.number, factor = 1d, dimension = 1, digits = places, suffix = Lowered(suffix) },
            ReadoutFormat.Measured { Notation: Notation.Spatial { Power: var power, Places: var places } }
                => new rhino_format { kind = rhino_format_kind.length, factor = 1d, dimension = power, digits = places.IfNone(-1) },
            ReadoutFormat.Measured { Notation: Notation.Angle { Unit: var unit, Places: var places } } => new rhino_format {
                kind = rhino_format_kind.angle,
                factor = 1d,
                dimension = 1,
                digits = places.IfNone(-1),
                angle = unit switch {
                    UnitsNet.Units.AngleUnit.Radian => DimensionStyle.AngleDisplayFormat.Radians,
                    UnitsNet.Units.AngleUnit.Gradian => DimensionStyle.AngleDisplayFormat.Grads,
                    _ => _angles,
                },
            },
            ReadoutFormat.Measured { Notation: Notation.Time } => Split(ReadoutFormat.Clock),
            ReadoutFormat.Measured { Notation: Notation.Physical { Unit: var unit, Places: var places } } => new rhino_format {
                kind = rhino_format_kind.number,
                factor = UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(unit).ConversionFromBase switch {
                    { NestedFunction: null, Exponent: 1 } conversion when conversion.ConstantTerm.ToDouble() is 0d => conversion.Coefficient.ToDouble(),
                    var conversion => Failing(Fault.Of(RhinoReason.Unsupported, (unit, conversion)), 1d),
                },
                dimension = 1,
                digits = places.IfNone(-1),
                suffix = Lowered(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(unit, _culture)),
            },
            ReadoutFormat.Split { Pieces: var pieces } => Split(pieces),
            ReadoutFormat.Named { Labels: var labels } => new rhino_format {
                kind = rhino_format_kind.item,
                factor = 1d, dimension = 1, digits = -1, items = _texts.Add(labels, Lowered),
            },
        });

    private rhino_format Split(Seq<SplitPiece> pieces)
        => new() {
            kind = rhino_format_kind.split,
            factor = 1d,
            dimension = 1,
            digits = -1,
            pieces = _pieces.Add(pieces, piece => new rhino_piece { radix = piece.Radix, separator = Lowered(piece.Separator), padding = piece.Padding }),
        };

    private rhino_range Lowered(Readout readout, WidgetStyle style, StyleEnvironment environment)
        => _readoutRuns.Add(readout.Runs, run => (run switch {
            ReadoutRun.Text { Content: var content } => new rhino_readout_run { kind = rhino_readout_kind.text, text = Lowered(content) },
            ReadoutRun.Value { Of: var value, Format: var format } => new rhino_readout_run { kind = rhino_readout_kind.value, value = Lowered(value), format = Lowered(format) },
            ReadoutRun.Field field => new rhino_readout_run {
                kind = rhino_readout_kind.value, value = Lowered(field.Of.Number()), format = Lowered(field.Format),
                field = new() { first = First(field.Of), count = 1u }, accelerator = field.Accelerator.Map(char.ToUpperInvariant).IfNone(default(char)),
            },
            ReadoutRun.Displacement => new rhino_readout_run { kind = rhino_readout_kind.displacement },
        }) with {
            unless = Lowered(run.When <= 0d),
            size = run.Size.Map(Lowered).IfNone(default(rhino_scalar)),
            accent = Lowered(run.Accent),
            refused = run is ReadoutRun.Field { Of.Refused.IsSome: true } ? s_whole : Lowered(run.Refused),
            font = Indexed(run.Weight, weight => Lettered(style with { Weight = weight }, environment)),
        });

    private uint Lettered(WidgetStyle style, StyleEnvironment environment)
        => Lowered((
            style.Face.IfNone(environment.Face),
            style.Weight.Filter(static weight => weight is not Font.FontWeight.Unset).IfNone(Font.FontWeight.Normal),
            style.Slant.Filter(static slant => slant is not Font.FontStyle.Unset).IfNone(Font.FontStyle.Upright),
            style.Stretch.Filter(static stretch => stretch is not Font.FontStretch.Unset).IfNone(Font.FontStretch.Medium)));

    // --- [PARTS]

    private rhino_part Lowered((WidgetPart Part, uint Style, uint Readout, uint Label, uint Candidate) laid, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image) {
        Option<(WidgetPart NegativeY, WidgetPart PositiveY)> transverse = laid.Part.Input is PartInput.Hold hold ? hold.Transverse : None;
        return Framed(laid.Part.Frame) with {
            shown = laid.Part.Shown.Map(Lowered).IfNone(s_whole),
            repeat = laid.Part.Repeat.Map(held => Lowered(held.Count)).IfNone(s_whole),
            repeat_offset = laid.Part.Repeat.Map(held => Lowered(held.Offset)).IfNone(default(rhino_place)),
            repeat_rotation = laid.Part.Repeat.Map(held => Lowered(held.Rotation)).IfNone(default(rhino_scalar)),
            input = Lowered(laid.Part.Input, laid.Candidate),
            primitives = _primitives.Each(laid.Part.Primitives, primitive => Lowered(primitive, laid, environment, image).Iter(row => _primitives.Add(row))),
            motions = _motions.Add(laid.Part.Motions, Lowered),
            readout = laid.Part.Readout.Map(readout => Lowered(readout, Styled(laid.Readout), environment)).IfNone(default(rhino_range)),
            tooltip = (laid.Part.Tooltip | laid.Part.Input.Held.Map(static held => held.Name)).Map(Lowered).IfNone(default(rhino_range)),
            step = Indexed(laid.Part.Step | laid.Part.Input.Held | laid.Part.Fields.Head, First),
            scroll = Indexed(laid.Part.Scroll | laid.Part.Step | laid.Part.Input.Held, First),
            secondary = Indexed(laid.Part.Secondary, Edited),
            click = Indexed(laid.Part.Click, Edited),
            viewport = laid.Part.Viewport.IfNone(Guid.Empty),
            negative_y = transverse.Map(path => Index(path.NegativeY)).IfNone(0u),
            positive_y = transverse.Map(path => Index(path.PositiveY)).IfNone(0u),
            group = Index(laid.Part.Group.IfNone(laid.Part)),
            style = laid.Style,
            readout_style = laid.Readout,
            rank = laid.Part.Rank.Map(static rank => (uint)rank + 1u).IfNone(0u),
        };
    }

    private WidgetStyle Styled(uint style) => _requests.GetAt((int)style).Value;

    private rhino_part Framed(PartFrame frame)
        => frame switch {
            PartFrame.Model { Plane: var plane } => new rhino_part { frame_kind = rhino_frame_kind.model, frame = plane, origin = At(plane.Origin) },
            PartFrame.Sized { Plane: var plane } => new rhino_part { frame_kind = rhino_frame_kind.sized, frame = plane, origin = At(plane.Origin) },
            PartFrame.Facing { Origin: var origin } => new rhino_part { frame_kind = rhino_frame_kind.facing, frame = Plane.WorldXY, origin = Lowered(origin) },
        };

    private rhino_input Lowered(PartInput input, uint candidate)
        => input switch {
            PartInput.Passive => new rhino_input { kind = rhino_input_kind.passive },
            PartInput.Press { Run: var run } => new rhino_input { kind = rhino_input_kind.press, edit = Edited(run) },
            PartInput.Choose { Of: var bound, Value: var value } => new rhino_input { kind = rhino_input_kind.choose, component = First(bound), choice = value },
            PartInput.Hold { Drag: var drag } => new rhino_input { kind = rhino_input_kind.hold, drag = _drags.Add(Lowered(drag)) },
            PartInput.Enclose { Members: var members } => new rhino_input {
                kind = rhino_input_kind.enclose,
                joins = _joins.Add(members, member => new rhino_join { when = s_whole, component = First(member.Flag) }),
                places = Lowered(members, member => Lowered(member.At)),
            },
            PartInput.Carry { Drop: var drop, Onto: var onto } => new rhino_input { kind = rhino_input_kind.carry, edit = Edited(drop), onto = onto, candidate_style = candidate },
        };

    // --- [MOTIONS]

    private rhino_motion Lowered(Motion motion)
        => (motion switch {
            Motion.Translate { By: var by, Plane: var plane, Axes: var axes } => Moved(rhino_motion_kind.translate, by, plane, axes),
            Motion.Rotate { By: var by, Plane: var plane, Axes: var axes } => Moved(rhino_motion_kind.rotate, by, plane, axes),
            Motion.Scale { By: var by, Plane: var plane, Axes: var axes } => Moved(rhino_motion_kind.scale, by, plane, axes),
            Motion.Along { By: var by, Rail: var rail } => new rhino_motion {
                kind = rhino_motion_kind.along,
                plane = Plane.WorldXY,
                components = Run(by),
                rail = Lowered(rail),
            },
            Motion.Outward { By: var by, Rail: var rail, Plane: var plane } => new rhino_motion {
                kind = rhino_motion_kind.outward,
                plane = plane,
                axes = Axes.Z.Mask,
                components = Run(by),
                rail = Lowered(rail),
            },
        }) with {
            origin = motion.Origin.Match(Some: Lowered, None: () => At(motion.Frame.Origin)),
            spans = Lowered(motion.Spans),
            flags = (motion is Motion.Along { FollowsTangent: true } or Motion.Outward { FollowsTangent: true } ? rhino_motion_flags.follows_tangent : rhino_motion_flags.none)
                | (motion.GripFrame ? rhino_motion_flags.grip_frame : rhino_motion_flags.none),
        };

    private rhino_motion Moved(rhino_motion_kind kind, Bound by, Plane plane, Axes axes) => new() { kind = kind, plane = plane, axes = axes.Mask, components = Run(by) };

    private static rhino_path_flags CurveFlags(Primitive.Path path)
        => (path.Interpolated ? rhino_path_flags.interpolated : rhino_path_flags.none)
            | (path.Closed ? rhino_path_flags.closed : rhino_path_flags.none);

    private uint Lowered(Rail rail)
        => _railed.TryGetValue(rail, out uint at) ? at
        : _railed[rail] = _rails.Add((rail.Shape switch {
            RailShape.Geometry { Curve: var curve } => new rhino_rail { geometry = Crossed(curve) },
            RailShape.Path { Value.Through.Count: < 2 and var count } => Failing(Fault.Of(RhinoReason.Missing, count), default(rhino_rail)),
            RailShape.Path { Value: var path } => new rhino_rail { places = Lowered(path.Through, Lowered), degree = path.Degree, path_flags = CurveFlags(path) },
            RailShape.Circular or RailShape.Stationed => new rhino_rail { geometry = Crossed(rail.Fixed(), Some(rail.Shape)) },
        })
            with {
            from = Lowered(rail.From),
            to = Lowered(rail.To),
            flags = rail.ByLength ? rhino_rail_flags.by_length : rhino_rail_flags.none,
            curve = rail.Scaling.Lowered,
        });

    // --- [DRAGS]

    private rhino_drag Lowered(Drag drag)
        => new() {
            constraint = drag.Guide.LowerConstraint(Crossed),
            draw_bounds = drag.Guide.DrawBounds.IfNone(default(BoundingBox)),
            base_object = drag.Guide.BaseReference,
            @base = Lowered(drag.Base.ToSeq(), Lowered),
            distance = Indexed(drag.Distance, distance => _scalars.Add(new rhino_scalar { constant = distance })),
            motions = _motions.Add(drag.Motions, Lowered),
            joins = _joins.Add(drag.Joins, join => new rhino_join { when = Lowered(join.When), component = First(join.Of) }),
            snap_points = Lowered(drag.SnapPoints, At),
            snap_curves = _snapCurves.Add(drag.SnapCurves, curve => new rhino_snap_curve {
                rail = Lowered(curve.Rail),
                extent = curve.Extent.Lowered,
                flags = (rhino_snap_curve_flags)curve.Snaps,
                inference = (rhino_inference_flags)curve.Inference,
            }),
            construction_points = Lowered(drag.ConstructionPoints, At),
            previews = _objects.Add(drag.Previews.AsSpan()),
            pressure = Indexed(drag.Pressure, First),
            elevator = (int)drag.Guide.Elevator,
            flags = drag.Guide.Flags | (drag.Scrub.IsSome ? rhino_drag_flags.scrub : rhino_drag_flags.none)
                | (drag.GridSnap ? rhino_drag_flags.grid_snap : rhino_drag_flags.none)
                | drag.Ruling.Map(static ruling => ruling.Enabled ? rhino_drag_flags.ruler_snap : rhino_drag_flags.free_ruler).IfNone(rhino_drag_flags.none),
            excluded = drag.Guide.ExcludedObject,
        };

    // --- [PRIMITIVES]

    private Seq<rhino_primitive> Lowered(
        Primitive primitive, (WidgetPart Part, uint Style, uint Readout, uint Label, uint Candidate) laid, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image)
        => primitive switch {
            Primitive.Geometry { Value: Point point } => [Point(At(point.Location))],
            Primitive.Geometry shape => [new rhino_primitive {
                kind = rhino_primitive_kind.geometry,
                fill = Lowered(shape.Fill, environment),
                data = new() { geometry = new() {
                    geometry = Crossed(shape.Value), texture = shape.Texture.Map(Lowered).IfNone(default(rhino_range)),
                    display = shape.Display, feature_angle = shape.FeatureAngle,
                    lighting = shape.Material.Map(static material => material.Lit ? rhino_preview_lighting.shaded : rhino_preview_lighting.unlit).IfNone(rhino_preview_lighting.automatic),
                    gloss = shape.Material.Map(static material => (float)material.Gloss).IfNone(0f),
                } },
            }],
            Primitive.Field field => [new rhino_primitive {
                kind = rhino_primitive_kind.field,
                data = new() { field = new() {
                    plane = field.Plane, program = (void*)(nint)field.Program.Handle, scalars = Lowered(field.Scalars),
                    left = field.Bounds.X.T0, bottom = field.Bounds.Y.T0, right = field.Bounds.X.T1, top = field.Bounds.Y.T1,
                } },
            }],
            Primitive.Burst when environment.Choices.Contains(DisplayChoice.LessMotion) => [],
            Primitive.Burst burst => [new rhino_primitive {
                kind = rhino_primitive_kind.burst,
                data = new() { burst = new() { at = Lowered(burst.At), seed = burst.Seed, count = burst.Count, span = burst.Span.TotalSeconds } },
            }],
            Primitive.Inset inset => [new rhino_primitive {
                kind = rhino_primitive_kind.inset,
                data = new() { inset = Framed(inset, environment, image) },
            }],
            Primitive.Painting painting => Failing(Fault.Of(RhinoReason.Missing, painting.View), Seq<rhino_primitive>()),
            Primitive.Built { Identity: var identity } => Failing(Fault.Of(RhinoReason.Missing, identity), Seq<rhino_primitive>()),
            Primitive.Sector sector => [new rhino_primitive {
                kind = rhino_primitive_kind.sector,
                fill = Lowered(sector.Fill, environment),
                hatch_pitch = sector.Hatch.Map(static hatch => hatch.Pitch).IfNone(0d),
                hatch_angle = sector.Hatch.Map(static hatch => hatch.Angle).IfNone(0d),
                data = new() {
                    sector = new() {
                        plane = sector.Plane,
                        origin = sector.Origin.Match(Some: Lowered, None: () => At(sector.Plane.Origin)),
                        inner = Lowered(sector.Inner),
                        outer = Lowered(sector.Outer),
                        from = Lowered(sector.From),
                        to = Lowered(sector.To),
                        start_arrow = sector.Start,
                        end_arrow = sector.End,
                    },
                },
            }],
            Primitive.Path { Through: [] } or Primitive.Samples { Values: [] } => [],
            Primitive.Path { Through: [var at] } => [Point(Lowered(at))],
            Primitive.Path path => [new rhino_primitive {
                kind = rhino_primitive_kind.path,
                fill = Lowered(path.Fill, environment),
                hatch_pitch = path.Hatch.Map(static hatch => hatch.Pitch).IfNone(0d),
                hatch_angle = path.Hatch.Map(static hatch => hatch.Angle).IfNone(0d),
                data = new() {
                    path = new() {
                        places = Lowered(path.Through, Lowered),
                        degree = path.Degree,
                        start_arrow = path.Start,
                        end_arrow = path.End,
                        flags = CurveFlags(path) | (path.ScreenRectangle ? rhino_path_flags.screen_rectangle : rhino_path_flags.none),
                    },
                },
            }],
            Primitive.Samples { Values: [var value], Across: var across, Along: var along }
                => [Point(Lowered(new ScalarPoint(across.From, along.From + (along.To - along.From) * value, 0d)))],
            Primitive.Samples { Values: var values, Across: var across, Along: var along } => [new rhino_primitive {
                kind = rhino_primitive_kind.path,
                data = new() { path = new() { samples = _scalars.Add(values, static value => new rhino_scalar { constant = value }),
                    spans = Lowered(Seq(across, along)), degree = 1 } },
            }],
            Primitive.Ruler ruler => [new rhino_primitive { kind = rhino_primitive_kind.ruler,
                fill = Lowered(ruler.Stroke, environment), data = new() { ruler = Lowered(ruler, laid.Label) } }],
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
            Primitive.Label held => [Labeled(held, Lowered(held.At), Styled(laid.Style), environment)],
            Primitive.Image { Of: var of, At: var at, Width: var width, Height: var height } => [new rhino_primitive {
                kind = rhino_primitive_kind.image,
                data = new() { image = new() { image = image(of), at = Lowered(at), width = Lowered(width), height = Lowered(height) } },
            }],
            Primitive.Object { Id: var id } => [new rhino_primitive { kind = rhino_primitive_kind.@object, data = new() { @object = id } }],
            Primitive.Grip { At: var at, Dot: var dot, Direction: var direction } => Seq(Point(Lowered(at)))
                + dot.Map(text => Labeled(new Primitive.Label(text, at), Lowered(at), Styled(laid.Style), environment)).ToSeq()
                + direction.Map(mark => new rhino_primitive {
                    kind = rhino_primitive_kind.path,
                    data = new() {
                        path = new() {
                            places = Lowered(Seq(at, at + mark.Along * mark.Length.IfNone(1f)), Lowered),
                            degree = 1,
                            start_arrow = mark.OneWay ? DimensionStyle.ArrowType.None : DimensionStyle.ArrowType.SolidTriangle,
                            end_arrow = DimensionStyle.ArrowType.SolidTriangle,
                        },
                    },
                }).ToSeq(),
            CameraPicture picture => Failing(Fault.Of(RhinoReason.Invalid, picture.Identity), Seq<rhino_primitive>()),
        };

    private rhino_inset Framed(Primitive.Inset inset, StyleEnvironment environment, Func<DisplayImage, rhino_handle> image) {
        rhino_inset frame = new() {
            center = Lowered(inset.Center), zoom = Lowered(inset.Zoom), radius = Lowered(inset.Radius), places = Lowered(inset.Places),
            anchor = Lowered(inset.Anchor.ToSeq(), Lowered),
            clip = inset.Clip.Map(outline => 1u + Crossed(outline)).IfNone(0u),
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
                => Failing(Fault.Of(RhinoReason.Invalid, model), frame),
            Primitive.Inset.Model model => frame with {
                viewport = model.Viewport.IfNone(Guid.Empty),
                mode = model.Mode.IfNone(Guid.Empty),
                objects = _objects.Add(model.Objects.AsSpan()),
                geometry = _insetGeometry.Add(model.PreviewGeometry, Crossed),
                camera_axes = Lowered(model.Camera.Oriented.ToSeq().Bind(static plane => Seq((Point3d)plane.XAxis, (Point3d)plane.YAxis)), At),
                layers = _insetLayers.Add(model.Layers.Filter(static layer => !layer.Objects.IsEmpty || !layer.PreviewGeometry.IsEmpty), layer => new rhino_inset_layer {
                    objects = _objects.Add(layer.Objects.AsSpan()),
                    geometry = _insetGeometry.Add(layer.PreviewGeometry, Crossed),
                    mode = layer.Mode.IfNone(Guid.Empty),
                    ink = layer.Ink.Map(ink => Colors(ink, environment, floor: 0d, opaque: true).Shown).IfNone(default(rhino_color)),
                }),
                section = Lowered(model.Sections.Bind(static plane => Seq(plane.Origin, (Point3d)plane.Normal)), At),
                edge = Lowered(model.Camera.Fit.ToSeq(), fit => Lowered(fit.Edge)),
                minimum = model.Camera.Fit.Map(fit => Lowered(fit.Minimum)).IfNone(default(rhino_scalar)),
                image = model.Annotations.Map(image).IfNone(default(rhino_handle)),
                flags = (model.Annotations.IsSome ? rhino_inset_flags.annotations : default)
                    | (model.Selection ? rhino_inset_flags.selection : default),
            },
            Primitive.Inset.Pixels pixels => frame with {
                image = image(pixels.Picture),
                sample = new Vector2d(pixels.Sample.Vector.X, pixels.Sample.Vector.Y),
            },
            Primitive.Inset.Texture texture when (nint)texture.Surface.Handle is 0 => Failing(Fault.Of(RhinoReason.Missing, texture), frame),
            Primitive.Inset.Texture texture when texture.Surface.FramebufferOnly || texture.Surface.StorageMode is MTLStorageMode.Memoryless
                => Failing(Fault.Of(RhinoReason.Unsupported, texture), frame),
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
                    readout = Lowered(label.Readout, style, environment),
                    along = Lowered(label.Along.ToSeq(), static held => At((Point3d)held)),
                    rail = Indexed(label.Rail, Lowered),
                    places = Lowered(label.Places),
                    most = label.Most,
                    priority = label.Priority,
                    flags = label.Leads ? rhino_label_flags.leads : rhino_label_flags.none,
                },
            },
        };

    private rhino_range Lowered(Seq<LabelPlace> places)
        => _placed.TryGetValue(places, out rhino_range held) ? held
        : _placed[places] = _labelPlaces.Add(places, static place => new rhino_label_place {
            offset = place.Offset,
            cost = place.Cost, horizontal = place.Horizontal, vertical = place.Vertical,
        });

    private static rhino_primitive Point(rhino_place at) => new() { kind = rhino_primitive_kind.point, data = new() { point = at } };

    private rhino_range Lowered(Option<Gradient> fill, StyleEnvironment environment) => Indexed(fill, gradient => _gradients.Add(Fill(gradient, environment)));

    private rhino_ruler Lowered(Primitive.Ruler ruler, uint label) {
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
            drawn_from = Lowered(from),
            drawn_to = Lowered(to),
            graduations = _graduations.Add(ruler.Graduations, graduation => new rhino_graduation {
                step = graduation.Step, marks = Lowered(graduation.Marks), format = Lowered(graduation.Format),
            }),
            rail = Lowered(ruler.Rail),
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
            component = Indexed(ruler.SnapTo, First),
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

    // --- [STYLES]

    private static readonly ImmutableArray<(rhino_style_state State, Option<WidgetStyleState> Of)> s_entered =
        [.. Enum.GetValues<rhino_style_state>().Select(static state => (state, toSeq(WidgetStyleState.Items).Find(held => held.Lowered == state)))];

    private (rhino_style Shown, rhino_style Alternate) Style(WidgetStyle style, StyleEnvironment environment) {
        WidgetStyle idle = style with { States = [] };
        (rhino_paint preview, rhino_paint alternatePreview) = Paint(style.Preview, idle: None, environment, environment.Floor(4.5d), opaque: false);
        (rhino_state_style Shown, rhino_state_style Alternate) resting = Stated(idle, idle, marked: false, environment);
        rhino_style lowered = new() {
            preview = preview,
            shadow = (from cast in style.Shadow
                      from box in Settled(environment.Shadowed(style))
                      from image in environment.Shadows.Find(box)
                      select new rhino_shadow { image = image, offset = cast.Offset, blur = cast.Blur }).IfNone(default(rhino_shadow)),
            leave = style.Leave.Map(timing => Settled(Motion.Timed(timing, environment.Choices.Contains(DisplayChoice.LessMotion)))).IfNone(default(rhino_transition)),
            font = Lettered(style, environment),
            inset = style.Inset.IfNone(Vector2d.Zero),
            fade = style.Fade.IfNone(default(Interval)),
            approach = style.Reveal.Map(static reveal => reveal.Approach).IfNone(default(Interval)),
            cover = style.Cover.IfNone(0d),
            gap = style.Gap.IfNone(0d),
            pickbox_radius = style.PickboxRadius.IfNone(environment.PickboxRadius),
            occluded_opacity = style.OccludedOpacity.IfNone(style.Depth.Exists(static depth => depth == WidgetDepth.XRay) ? 0.30d : 0d),
            occluded_dash = style.OccludedDash.Map(static dash => new Interval(dash.On, dash.Off)).IfNone(default(Interval)),
            inactive_opacity = style.InactiveOpacity.IfNone(1d),
            inactive_width = style.InactiveWidth.IfNone(1d),
            ghosted_opacity = style.GhostedOpacity.IfNone(0d),
            tracking = style.Tracking.IfNone(0d),
            point_style = style.Point.IfNone(PointStyle.Simple),
            point_rotation = style.PointRotation.IfNone(0f),
            taper_position = style.Taper.Map(static taper => taper.Position).IfNone(0f),
            taper_thickness = style.Taper.Map(static taper => taper.Thickness).IfNone(0f),
            end_thickness = style.Taper.Map(static taper => taper.End).IfNone(0f),
            flags = (style.Uppercase.IfNone(noneValue: false) ? rhino_style_flags.uppercase : rhino_style_flags.none)
                | (style.Taper.IsSome ? rhino_style_flags.taper : rhino_style_flags.none)
                | (style.Blend.Exists(static blend => blend is SKBlendMode.Plus) ? rhino_style_flags.add : rhino_style_flags.none)
                | style.Depth.Map(static depth => depth.Lowered).IfNone(rhino_style_flags.none),
            reveal = style.Reveal.Map(static reveal => reveal.Lowered).IfNone(rhino_reveal.always),
        };
        rhino_style alternate = lowered with { preview = alternatePreview };
        ImmutableArray<(rhino_state_style Shown, rhino_state_style Alternate)> states = ImmutableArray.CreateRange(s_entered, row => (
            Own: row.Of.Bind(style.States.Find),
            Marked: environment.Choices.Contains(DisplayChoice.WithoutColor) && row.State is rhino_style_state.hover
                or rhino_style_state.pressed or rhino_style_state.selected) switch {
                    ( { IsNone: true }, false) => resting,
                    var (own, marked) => Stated(idle, own.Map(idle.Combine).IfNone(idle), marked, environment),
                });
        ImmutableArray.CreateRange(states, static state => state.Shown).AsSpan().CopyTo(lowered.states);
        ImmutableArray.CreateRange(states, static state => state.Alternate).AsSpan().CopyTo(alternate.states);
        return (lowered, alternate);
    }

    private rhino_gradient Fill(Gradient gradient, StyleEnvironment environment)
        => new() {
            from = Lowered(gradient.From),
            to = Lowered(gradient.To),
            repeat = Lowered(gradient.Repeat),
            stops = StopRows(gradient.Stops, environment, environment.Floor(4.5d), opaque: false).Shown,
            type = gradient.Type,
        };

    private (rhino_state_style Shown, rhino_state_style Alternate) Stated(WidgetStyle idle, WidgetStyle state, bool marked, StyleEnvironment environment) {
        (rhino_paint fill, rhino_paint alternateFill) = Paint(state.Fill, idle.Fill, environment, environment.Floor(4.5d), environment.Solid && state.Ink.IsSome);
        (rhino_paint stroke, rhino_paint alternateStroke) = Paint(state.Stroke, idle.Stroke, environment, environment.Floor(4.5d), opaque: false);
        (rhino_paint ink, rhino_paint alternateInk) = Paint(state.Ink, idle.Ink, environment, environment.Floor(7d), opaque: false);
        (rhino_paint halo, rhino_paint alternateHalo) = Paint(marked ? state.Halo | Some<WidgetPaint>(WidgetStyleSheet.GroundHalo)
            : state.Halo, idle.Halo, environment, environment.Floor(4.5d), opaque: false);
        rhino_state_style shown = Cornered(new rhino_state_style {
            fill = fill,
            stroke = stroke,
            ink = ink,
            halo = halo,
            width = Lowered(state.Width.IfNone(0d) * double.Max(state.WidthFactor.IfNone(1d), marked ? 1.5d : 0d) + environment.Floor(0.5d)),
            opacity = Lowered(state.Opacity.Map(stated => environment.Solid && stated is Scalar.Constant { Amount: > 0d and < 1d } ? 1d : stated).IfNone(1d)),
            extent = Lowered(state.Extent.IfNone(0d)),
            inner = Lowered(state.Inner.IfNone(0d)),
            font_size = Lowered(state.FontSize.IfNone(0d)),
            font = (state.Face, state.Weight, state.Slant, state.Stretch) == (idle.Face, idle.Weight, idle.Slant, idle.Stretch) ? 0u : Lettered(state, environment) + 1u,
            transition = state.Transition.Map(timing => Settled(Motion.Timed(timing, environment.Choices.Contains(DisplayChoice.LessMotion)))).IfNone(default(rhino_transition)),
            halo_width = state.HaloWidth.IfNone(marked ? 1d : 0d) + environment.Floor(0.5d),
            dash_on = state.Dash.Map(static dash => dash.On).IfNone(0d),
            dash_off = state.Dash.Map(static dash => dash.Off).IfNone(0d),
        }, state.Corners.IfNone(default(Corners)));
        return (shown, shown with { fill = alternateFill, stroke = alternateStroke, ink = alternateInk, halo = alternateHalo });
    }

    private static rhino_state_style Cornered(rhino_state_style row, Corners corners) {
        ReadOnlySpan<float> radii = [corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft];
        radii.CopyTo(row.corners);
        return row;
    }

    private (rhino_paint Shown, rhino_paint Alternate) Paint(Option<WidgetPaint> paint, Option<WidgetPaint> idle, StyleEnvironment environment, double floor, bool opaque)
        => paint.Map(held => held switch {
            WidgetPaint.Fixed { Color: var color } => Each(Colors(color, environment, floor, opaque), default(rhino_paint), static (row, lowered) => row with { color = lowered }),
            WidgetPaint.Hsv hsv => Shared(new rhino_paint { color_components = Hued(hsv) }),
            WidgetPaint.Ramp { At: var at, Stops: var stops } => Each(StopRows(stops, environment, floor, opaque),
                new rhino_paint { at = Lowered(at) }, static (row, rows) => row with { stops = rows }),
            WidgetPaint.Shifted { By: var by } => Paint(Settled(idle.Traverse(prior => by.FoldM(prior,
                static (current, modifier) => current.Modified(modifier)).As()).As()), idle: None, environment, floor, opaque),
        }).IfNone(default((rhino_paint Shown, rhino_paint Alternate)));

    private (rhino_color Shown, rhino_color Alternate) Colors(ColorBinding binding, StyleEnvironment environment, double floor, bool opaque)
        => (Settled(environment.Color(binding, environment.Grounds.Shown, floor, opaque)), Settled(environment.Color(binding, environment.Grounds.Alternate, floor, opaque)));

    private (rhino_range Shown, rhino_range Alternate) StopRows(Seq<GradientStop> stops, StyleEnvironment environment, double floor, bool opaque) {
        (rhino_stop Shown, rhino_stop Alternate)[] rows = [.. stops.AsEnumerable().Select(stop => stop.Color.Match(
            Left: binding => Each(Colors(binding, environment, floor, opaque),
                new rhino_stop { position = Lowered(stop.Position) }, static (row, color) => row with { color = color }),
            Right: hsv => Shared(new rhino_stop { position = Lowered(stop.Position), color_components = Hued(hsv) })))];
        rhino_range lowered = _stops.Add(System.Array.ConvertAll(rows, static row => row.Shown));
        return (lowered, System.Array.TrueForAll(rows, static row => row.Shown.color.argb == row.Alternate.color.argb)
            ? lowered
            : _stops.Add(System.Array.ConvertAll(rows, static row => row.Alternate)));
    }

    private rhino_range Hued(WidgetPaint.Hsv paint) => _scalars.Add(Seq(paint.Hue, paint.Saturation, paint.Value, paint.Alpha), Lowered);

    private static (TRow Shown, TRow Alternate) Shared<TRow>(TRow row) => (row, row);

    private static (TRow Shown, TRow Alternate) Each<T, TRow>((T Shown, T Alternate) pair, TRow row, Func<TRow, T, TRow> write) => (write(row, pair.Shown), write(row, pair.Alternate));

    // --- [GEOMETRY]

    private uint Crossed(GeometryBase geometry) => Crossed(geometry, None);

    private uint Crossed(GeometryBase geometry, Option<RailShape> rail) {
        int at = _crossings.IndexOf(geometry);
        _ = at >= 0 || _crossings.TryAdd(geometry, (Interop.NativeGeometryConstPointer(geometry), geometry.DataCRC(0u) switch {
            var crc when crc is not 0u || geometry.DataCRC(1u) is not 1u => Some(crc),
            _ => None,
        }, rail));
        return (uint)(at >= 0 ? at : _crossings.Count - 1);
    }

    // --- [CROSSING]

    public bool Shaped(DisplayList other)
        => _laid.Count == other._laid.Count
        && _bounds.Keys.SequenceEqual(other._bounds.Keys)
        && _crossings.Count == other._crossings.Count
        && Pool.Equal(in _header, in other._header)
        && Shapes.Zip(other.Shapes).All(static pair => pair.First.Same(pair.Second))
        && _crossings.Zip(other._crossings).All(static pair => SameGeometry(pair.First, pair.Second))
        && _laid.Zip(other._laid).All(static pair => (pair.First.Part, pair.Second.Part) switch {
            ( { Input: PartInput.Hold } first, { Input: PartInput.Hold } second) => first.HoverKey == second.HoverKey,
            (var first, var second) => first.SharesTarget(second),
        });

    public rhino_status Add(rhino_session* session, rhino_display_callbacks callbacks, rhino_handle* list) {
        rhino_display_list rows = Headed(None);
        rhino_status status = HostNative.rhino_display_list_add(session, &rows, callbacks, list);
        GC.KeepAlive(this);
        return status;
    }

    public rhino_status Revalue(rhino_session* session, rhino_handle list, DisplayList prior, bool animate)
        => _values.Rows.SequenceEqual(prior._values.Rows) ? rhino_status.done
            : SetValues(session, list, _values.Rows, animate ? Transition : default);

    public rhino_status Define(rhino_session* session, rhino_handle list, DisplayList prior) {
        rhino_display_list rows = Headed(Some(prior));
        rhino_status status = HostNative.rhino_display_list_define(session, list, &rows);
        GC.KeepAlive(this);
        return status;
    }

    private rhino_display_list Headed(Option<DisplayList> prior) {
        _geometries.Rewritten([.. _crossings.Select((crossing, at) => prior.Exists(held => at < held._crossings.Count
            && SameGeometry(crossing, held._crossings.GetAt(at))) ? 0 : crossing.Value.Pointer)]);
        rhino_display_list rows = _header;
        System.Array.ConvertAll(All, static pool => pool.Native).CopyTo(rows.pools);
        return rows;
    }

    private static bool SameGeometry(KeyValuePair<CommonObject, (nint Pointer, Option<uint> Crc, Option<RailShape> Rail)> left,
        KeyValuePair<CommonObject, (nint Pointer, Option<uint> Crc, Option<RailShape> Rail)> right)
        => left.Value.Crc.IsSome && left.Value.Crc == right.Value.Crc
            && (ReferenceEquals(left.Key, right.Key) || (left.Value.Rail.IsSome && left.Value.Rail == right.Value.Rail));

    public static rhino_status SetValues(rhino_session* session, rhino_handle list, ReadOnlySpan<double> values, rhino_transition transition) {
        fixed (double* data = values)
            return HostNative.rhino_display_list_values_set(session, list, 0u, data, (nuint)values.Length, transition);
    }

    // --- [REFUSALS]

    public rhino_status Refused(rhino_session* session, rhino_refused_row* refused) {
        rhino_display_list rows = Headed(None);
        rhino_status status = HostNative.rhino_display_list_refusal_read(session, &rows, refused);
        GC.KeepAlive(this);
        return status;
    }

    public string Named(rhino_refused_row refused)
        => Owner(refused).Match(
            Some: name => $"{refused.pool} {refused.row} ({name})",
            None: () => $"{refused.pool} {refused.row}");

    private Option<string> Owner(rhino_refused_row refused)
        => refused.pool switch {
            rhino_display_pool.components or rhino_display_pool.values => toSeq(_bounds.Values)
                .Find(held => refused.row >= held.First && refused.row - held.First < held.Codec.Count).Map(static held => held.Bound.Name),
            rhino_display_pool.parts => Titled((int)refused.row),
            rhino_display_pool.primitives => Holding(refused.row, static part => part.primitives),
            rhino_display_pool.readout_runs => Holding(refused.row, static part => part.readout),
            rhino_display_pool.motions => Holding(refused.row, static part => part.motions)
                || Holding(refused.row, part => Dragged(part).count is 0u ? default : _drags.Rows[(int)part.input.drag].motions),
            rhino_display_pool.drags => Holding(refused.row, Dragged),
            rhino_display_pool.styles => Holding(refused.row, static part => new() { first = part.style, count = 1u }),
            rhino_display_pool.landmarks or rhino_display_pool.operations or rhino_display_pool.scalars or rhino_display_pool.pieces
                or rhino_display_pool.formats or rhino_display_pool.graduations or rhino_display_pool.stops or rhino_display_pool.gradients
                or rhino_display_pool.fonts or rhino_display_pool.label_places or rhino_display_pool.rails or rhino_display_pool.joins
                or rhino_display_pool.snap_curves or rhino_display_pool.objects or rhino_display_pool.texts or rhino_display_pool.characters
                or rhino_display_pool.geometries or rhino_display_pool.inset_layers or rhino_display_pool.inset_geometry => None,
        };

    private static rhino_range Dragged(rhino_part part) => new() { first = part.input.drag, count = part.input.kind is rhino_input_kind.hold ? 1u : 0u };

    private Option<string> Holding(uint row, Func<rhino_part, rhino_range> range)
        => toSeq(_parts.Rows.ToArray()).Map((part, at) => (Range: range(part), At: at))
            .Find(held => row >= held.Range.first && row - held.Range.first < held.Range.count).Bind(held => Titled(held.At));

    private Option<string> Titled(int part)
        => toSeq(_laid).At(part)
            .Bind(static laid => laid.Part.Tooltip | laid.Part.Group.IfNone(laid.Part).Input.Held.Map(static bound => bound.Name));

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open<TState>(
        WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined,
        Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.FrameKey, bool>> readiness, IO<Unit> retire) where TState : notnull
        => Scopes.Serialized<(ShownWidget Shown, IO<Unit> Refreshed)>(serialize =>
                from scope in IO.env
                from peer in IO.lift(() => new WidgetPeer<TState>(source, document, defined, pictures, readiness, retire, serialize, scope))
                from shown in peer.Added
                from attached in peer.Attached
                from watched in peer.Watched
                from themed in peer.Themed
                select ((shown, peer.Refreshed), peer.Closed));

    public DisplayList Cleared() {
        System.Array.ForEach(All, static pool => pool.Clear());
        _bounds.Clear();
        _edits.Clear();
        _programs.Clear();
        _laid.Clear();
        _indices.Clear();
        _requests.Clear();
        _crossings.Clear();
        _strings.Clear();
        _formatted.Clear();
        _railed.Clear();
        _placed.Clear();
        _fonted.Clear();
        _faults.Clear();
        (_header, Transition, Targets, _controls, _culture) = (default, default, default, default, CultureInfo.InvariantCulture);
        return this;
    }
}
