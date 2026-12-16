using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Runtime;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Pool(rasm_rhino_display_pool kind) {
    public rasm_rhino_display_pool Kind { get; } = kind;

    public abstract rasm_rhino_span Native { get; }

    public abstract void Clear();

    public abstract bool Same(Pool other);

    public static bool Equal<T>(in T left, in T right) where T : unmanaged
        => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in left)).SequenceEqual(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in right)));
}

internal sealed class Pool<T>(rasm_rhino_display_pool kind) : Pool(kind) where T : unmanaged {

    // --- [STORAGE]

    private T[] _rows = [];
    private int _count;

    public ReadOnlySpan<T> Rows => _rows.AsSpan(0, _count);

    public ReadOnlyMemory<T> Held => _rows.AsMemory(0, _count);

    public override unsafe rasm_rhino_span Native => new() { data = _count is 0 ? null : (void*)Marshal.UnsafeAddrOfPinnedArrayElement(_rows, 0), count = (nuint)_count };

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

    public rasm_rhino_range Add(ReadOnlySpan<T> added) {
        added.CopyTo(Free(added.Length));
        _count += added.Length;
        return new() { first = (uint)(_count - added.Length), count = (uint)added.Length };
    }

    public rasm_rhino_range Rewritten(ReadOnlySpan<T> rows) {
        Clear();
        return Add(rows);
    }

    public rasm_rhino_range Add<TSource>(Seq<TSource> sources, Func<TSource, T> row) => Each(sources, source => Add(row(source)));

    public rasm_rhino_range Each<TSource>(Seq<TSource> sources, Action<TSource> add) {
        uint first = (uint)_count;
        sources.AsEnumerable().ForEach(add);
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
internal sealed class StyleEnvironment(Func<ThemeKey, Fin<Unicolour>> palette, Unicolour view, Unicolour alternate, LanguageExt.HashSet<DisplayChoice> choices, double pickboxRadius, string face) {
    private Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rasm_rhino_color>> _colors = [];
    private Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rasm_rhino_color>> _earlier = [];

    public LanguageExt.HashSet<DisplayChoice> Choices { get; } = choices;
    public double PickboxRadius { get; } = pickboxRadius;
    public string Face { get; } = face;
    public bool Dark { get; } = ColorModifier.IsDark(view);
    public bool Solid => Choices.Contains(DisplayChoice.LessTransparency) || Choices.Contains(DisplayChoice.MoreContrast);
    public HashMap<(double Blur, double Alpha, Corners Corners), rasm_rhino_handle> Shadows { get; private set; }

    public (Unicolour Shown, Unicolour Alternate) Grounds => (view, alternate);

    public double Floor(double raised) => Choices.Contains(DisplayChoice.MoreContrast) ? raised : 0d;

    public StyleEnvironment Renewed(HashMap<(double Blur, double Alpha, Corners Corners), rasm_rhino_handle> shadows) {
        (_colors, _earlier, Shadows) = (_earlier, _colors, shadows);
        _colors.Clear();
        return this;
    }

    public Fin<rasm_rhino_color> Color(ColorBinding binding, Unicolour ground, double floor, bool opaque)
        => _colors.TryGetValue((binding, ground, floor, opaque), out Fin<rasm_rhino_color>? held) ? held
        : _colors[(binding, ground, floor, opaque)] = _earlier.TryGetValue((binding, ground, floor, opaque), out Fin<rasm_rhino_color>? earlier) ? earlier
        : from color in RhinoTheme.Resolved(binding, palette, ground, floor)
          let shown = opaque ? ground.Mix(new Unicolour(ColourSpace.Rgb, color.Rgb.R, color.Rgb.G, color.Rgb.B), ColourSpace.Rgb, color.Alpha.A) : color
          select Native.Argb(RhinoTheme.ToColor(shown));
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class DisplayList : IDisposable {

    // --- [POOLS]

    private readonly Pool<rasm_rhino_component> _components = new(rasm_rhino_display_pool.components);
    private readonly Pool<double> _values = new(rasm_rhino_display_pool.values);
    private readonly Pool<rasm_rhino_operation> _operations = new(rasm_rhino_display_pool.operations);
    private readonly Pool<rasm_rhino_scalar> _scalars = new(rasm_rhino_display_pool.scalars);
    private readonly Pool<rasm_rhino_piece> _pieces = new(rasm_rhino_display_pool.pieces);
    private readonly Pool<rasm_rhino_format> _formats = new(rasm_rhino_display_pool.formats);
    private readonly Pool<rasm_rhino_graduation> _graduations = new(rasm_rhino_display_pool.graduations);
    private readonly Pool<rasm_rhino_stop> _stops = new(rasm_rhino_display_pool.stops);
    private readonly Pool<rasm_rhino_gradient> _gradients = new(rasm_rhino_display_pool.gradients);
    private readonly Pool<rasm_rhino_style> _styles = new(rasm_rhino_display_pool.styles);
    private readonly Pool<rasm_rhino_font> _fonts = new(rasm_rhino_display_pool.fonts);
    private readonly Pool<rasm_rhino_readout_run> _readoutRuns = new(rasm_rhino_display_pool.readout_runs);
    private readonly Pool<rasm_rhino_rail> _rails = new(rasm_rhino_display_pool.rails);
    private readonly Pool<rasm_rhino_motion> _motions = new(rasm_rhino_display_pool.motions);
    private readonly Pool<rasm_rhino_join> _joins = new(rasm_rhino_display_pool.joins);
    private readonly Pool<rasm_rhino_snap_curve> _snapCurves = new(rasm_rhino_display_pool.snap_curves);
    private readonly Pool<rasm_rhino_drag> _drags = new(rasm_rhino_display_pool.drags);
    private readonly Pool<rasm_rhino_primitive> _primitives = new(rasm_rhino_display_pool.primitives);
    private readonly Pool<rasm_rhino_part> _parts = new(rasm_rhino_display_pool.parts);
    private readonly Pool<Guid> _objects = new(rasm_rhino_display_pool.objects);
    private readonly Pool<rasm_rhino_range> _texts = new(rasm_rhino_display_pool.texts);
    private readonly Pool<char> _characters = new(rasm_rhino_display_pool.characters);
    private readonly Pool<nint> _geometries = new(rasm_rhino_display_pool.geometries);

    public DisplayList() {
        Shapes = [_components, _operations, _scalars, _pieces, _formats, _graduations, _stops, _gradients, _styles, _fonts, _readoutRuns, _rails, _motions, _joins,
            _snapCurves, _drags, _primitives, _parts, _objects, _texts, _characters];
        All = [.. Shapes.Append(_values).Append(_geometries).OrderBy(static pool => pool.Kind)];
    }

    private Pool[] Shapes { get; }

    private Pool[] All { get; }

    // --- [STATE]

    private static readonly rasm_rhino_scalar s_whole = new() { constant = 1d };

    private readonly OrderedDictionary<Key, (Bound Bound, uint First, BoundComponents Codec)> _bounds = [];
    private readonly Dictionary<StateEdit, uint> _edits = [with(ReferenceEqualityComparer.Instance)];
    private readonly List<(WidgetPart Part, uint Style, uint Readout, uint Label, uint Candidate)> _laid = [];
    private readonly Dictionary<WidgetPart, uint> _indices = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<(WidgetStyleSheet Sheet, WidgetStyle Own, WidgetRole Role, Option<uint> Series), WidgetStyle> _requests = [];
    private readonly OrderedDictionary<CommonObject, (nint Pointer, Option<uint> Crc)> _crossings = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<string, rasm_rhino_range> _strings = [with(StringComparer.Ordinal)];
    private readonly Dictionary<ReadoutFormat, uint> _formatted = [];
    private readonly Dictionary<Rail, uint> _railed = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<(string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch), uint> _fonted = [];
    private readonly List<Error> _faults = [];
    private rasm_rhino_display_list _header;
    private DimensionStyle.AngleDisplayFormat _angles;

    public rasm_rhino_transition Transition { get; private set; }

    public Seq<(Bound Bound, uint First, BoundComponents Codec)> Bounds => toSeq(_bounds.Values);

    public ReadOnlyMemory<double> Values => _values.Held;

    public Option<StateEdit> Edit(uint index) => toSeq(_edits).Find(row => row.Value == index).Map(static row => row.Key);

    // --- [LOWERING]

    public Fin<Unit> Lowered(Widget widget, WidgetPresence presence, Residence residence, rasm_rhino_presence_flags stated, StyleEnvironment environment, RhinoDoc doc,
        Func<DisplayImage, rasm_rhino_handle> image) {
        _angles = doc.DimStyles.Current.AngleFormat;
        Lay(widget, WidgetStyleSheet.Base.Combine(widget.StyleSheet).Combine(presence.StyleSheet));
        Write(widget.Frame, presence, residence, stated, environment, image);
        return _faults.Count is 0 ? unit : Error.Many(toSeq(_faults));
    }

    private T Settled<T>(Fin<T> outcome) where T : struct
        => outcome.IfFail(error => {
            _faults.Add(error);
            return default;
        });

    private uint First(Bound bound)
        => _bounds.TryGetValue(bound.Key, out (Bound Bound, uint First, BoundComponents Codec) held) ? held.First
        : Settled(BoundComponents.For(bound).Map(codec => {
            uint first = (uint)_values.Rows.Length;
            _values.Add(codec.Values(bound).AsSpan());
            _bounds[bound.Key] = (bound, first, codec);
            return first;
        }));

    private rasm_rhino_range Run(Bound bound) => new() { first = First(bound), count = (uint)_bounds[bound.Key].Codec.Count };

    private uint Edited(StateEdit edit) => _edits.TryGetValue(edit, out uint at) ? at : _edits[edit] = (uint)_edits.Count;

    public rasm_rhino_scalar Lowered(Scalar scalar)
        => scalar is Scalar.Constant { Amount: var constant } ? new() { constant = constant } : Program((uint)_operations.Rows.Length, scalar);

    private rasm_rhino_scalar Program(uint first, Scalar scalar) => new() { program = new() { first = first, count = Emit(scalar) - first } };

    public rasm_rhino_place Lowered(ScalarPoint place) => new() { x = Lowered(place.X), y = Lowered(place.Y), z = Lowered(place.Z) };

    private static rasm_rhino_place At(Point3d at) => new() { x = new() { constant = at.X }, y = new() { constant = at.Y }, z = new() { constant = at.Z } };

    public rasm_rhino_range Lowered(string text)
        => text.Length is 0 ? default
        : _strings.TryGetValue(text, out rasm_rhino_range held) ? held
        : _strings[text] = _characters.Add(text.AsSpan());

    private uint Lowered((string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch) font)
        => _fonted.TryGetValue(font, out uint at) ? at
        : _fonted[font] = _fonts.Add(new rasm_rhino_font { family = Lowered(font.Family), weight = font.Weight, style = font.Slant, stretch = font.Stretch });

    private rasm_rhino_range Lowered(Seq<Scalar> run) => _scalars.Add(run, Lowered);

    private rasm_rhino_range Lowered<T>(Seq<T> sources, Func<T, rasm_rhino_place> place)
        => _scalars.Each(sources, source => {
            rasm_rhino_place at = place(source);
            _scalars.Add(MemoryMarshal.Cast<rasm_rhino_place, rasm_rhino_scalar>(new ReadOnlySpan<rasm_rhino_place>(in at)));
        });

    private rasm_rhino_range Lowered(Seq<(Scalar From, Scalar To)> spans)
        => _scalars.Each(spans, span => {
            _scalars.Add(Lowered(span.From));
            _scalars.Add(Lowered(span.To));
        });

    private uint Emit(Scalar scalar)
        => 1u + scalar switch {
            Scalar.Constant { Amount: var value } => _operations.Add(new rasm_rhino_operation { kind = rasm_rhino_operation_kind.constant, constant = value }),
            Scalar.Read { Of: var bound, Component: var component, Kind: var kind } => _operations.Add(new rasm_rhino_operation { kind = kind, component = First(bound) + (uint)component }),
            Scalar.Placed { Of: var part, Axis: var axis } => _operations.Add(new rasm_rhino_operation { kind = rasm_rhino_operation_kind.placed, component = Index(part), axis = (uint)axis }),
            Scalar.State { Of: var part } => _operations.Add(new rasm_rhino_operation { kind = rasm_rhino_operation_kind.state, component = Index(part) }),
            Scalar.Applied { Operation: var operation, Left: var left, Right: var right } => Emitted(Emit(left), Emit(right), operation),
            Scalar.Uniform { Kind: var kind, Modifiers: var modifiers } => _operations.Add(new rasm_rhino_operation { kind = kind, component = Scalar.Masked(modifiers) }),
        };

    private uint Emitted(uint _, uint __, rasm_rhino_operation_kind operation) => _operations.Add(new rasm_rhino_operation { kind = operation });

    private uint Index(WidgetPart part) => _indices.TryGetValue(part, out uint at) ? at : Settled(Fin.Fail<uint>(Fault.Of(RhinoReason.Missing, typeof(WidgetPart))));

    // --- [LAYING]

    private void Lay(Widget widget, WidgetStyleSheet sheet)
        => widget.Parts.Filter(static part => !part.Primitives.Exists(static primitive => primitive is CameraPicture)).Iter(part => {
            uint at = (uint)_laid.Count;
            uint style = Requested(sheet, part.Role, part.Series, Gripped(part));
            _indices.TryAdd(part, at);
            _indices.TryAdd(part.Origin, at);
            _laid.Add((
                part,
                style,
                part.Readout.IsSome ? Requested(sheet, WidgetRole.Readout, part.Series, WidgetStyle.Empty) : style,
                part.Primitives.Exists(static primitive => primitive is Primitive.Ruler) ? Requested(sheet, WidgetRole.TickLabel, part.Series, WidgetStyle.Empty) : style,
                part.Input is PartInput.Carry ? Requested(sheet, WidgetRole.Candidate, part.Series, WidgetStyle.Empty) : style));
        });

    private static WidgetStyle Gripped(WidgetPart part)
        => part.Primitives.Choose(static primitive => Optional(primitive as Primitive.Grip)).Head.Map(grip => part.Style.Combine(new WidgetStyle {
            Point = grip.Point,
            Extent = grip.Radius.Map(static radius => (Scalar)(2d * radius)),
            Width = grip.Stroke.Map(static stroke => (Scalar)stroke),
        })).IfNone(part.Style);

    private uint Requested(WidgetStyleSheet sheet, WidgetRole role, Option<uint> series, WidgetStyle own) {
        int at = _requests.IndexOf((sheet, own, role, series));
        _ = at >= 0 || _requests.TryAdd((sheet, own, role, series), sheet[role, series].Combine(own));
        return (uint)(at >= 0 ? at : _requests.Count - 1);
    }

    // --- [ROWS]

    private void Write(Option<Bound<Plane>> frame, WidgetPresence presence, Residence residence, rasm_rhino_presence_flags stated, StyleEnvironment environment, Func<DisplayImage, rasm_rhino_handle> image) {
        _parts.Add(toSeq(_laid), laid => Lowered(laid, environment, image));
        (rasm_rhino_style Shown, rasm_rhino_style Alternate)[] styles = [.. _requests.Values.Select(request => Style(request, environment))];
        _styles.Add(System.Array.ConvertAll(styles, static style => style.Shown));
        uint alternated = System.Array.TrueForAll(styles, static style => Pool.Equal(in style.Shown, in style.Alternate)) ? 0u
            : _styles.Add(System.Array.ConvertAll(styles, static style => style.Alternate)).first;
        rasm_rhino_range framed = frame.Map(Run).IfNone(default(rasm_rhino_range));
        _components.Add(toSeq(_bounds.Values).Bind(held => Listed(held.Codec.Rows(held.Bound))), row => new rasm_rhino_component {
            range = row.Range,
            soft = row.Soft,
            increment = row.Increment,
            origin = row.Origin,
            rest = Indexed(row.Resting, rest => _scalars.Add(new rasm_rhino_scalar { constant = rest })),
            format = Lowered(row.Format),
            flags = row.Flags,
        });
        _header = new rasm_rhino_display_list {
            scale = double.Max(presence.Scale, 0.25d),
            singular = Lowered(residence.Named.Singular),
            plural = Lowered(residence.Named.Plural),
            frame = framed,
            presence = stated
                | (presence.Visible ? rasm_rhino_presence_flags.none : rasm_rhino_presence_flags.hidden)
                | (presence.Enabled ? rasm_rhino_presence_flags.none : rasm_rhino_presence_flags.disabled)
                | (environment.Dark ? rasm_rhino_presence_flags.dark : rasm_rhino_presence_flags.none),
            alternate = alternated,
        };
        Transition = Settled(Motion.Timed(WidgetStyleSheet.ValueTransition, environment.Choices.Contains(DisplayChoice.LessMotion)));
    }

    private Seq<T> Listed<T>(Fin<Seq<T>> outcome) => outcome.IfFail(error => Failing(error, Seq<T>()));

    private T Failing<T>(Error error, T fallback) {
        _faults.Add(error);
        return fallback;
    }

    private static rasm_rhino_range Indexed<T>(Option<T> held, Func<T, uint> first)
        => held.Map(value => new rasm_rhino_range { first = first(value), count = 1u }).IfNone(default(rasm_rhino_range));

    // --- [FORMATS]

    private uint Lowered(ReadoutFormat format)
        => _formatted.TryGetValue(format, out uint at) ? at
        : _formatted[format] = _formats.Add(format switch {
            ReadoutFormat.Measured { Dimension: Rasm.UI.Editing.Quantities.Dimension.Number { Places: var places, Suffix: var suffix } }
                => new rasm_rhino_format { kind = rasm_rhino_format_kind.number, factor = 1d, dimension = 1, digits = places, suffix = Lowered(suffix) },
            ReadoutFormat.Measured { Dimension: Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: var power, Places: var places } }
                => new rasm_rhino_format { kind = rasm_rhino_format_kind.length, factor = 1d, dimension = power, digits = places.IfNone(-1) },
            ReadoutFormat.Measured { Dimension: Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: var unit, Places: var places } } => new rasm_rhino_format {
                kind = rasm_rhino_format_kind.angle,
                factor = 1d,
                dimension = 1,
                digits = places.IfNone(-1),
                angle = unit switch {
                    UnitsNet.Units.AngleUnit.Radian => DimensionStyle.AngleDisplayFormat.Radians,
                    UnitsNet.Units.AngleUnit.Gradian => DimensionStyle.AngleDisplayFormat.Grads,
                    _ => _angles,
                },
            },
            ReadoutFormat.Measured { Dimension: Rasm.UI.Editing.Quantities.Dimension.Time } => Split(ReadoutFormat.Clock),
            ReadoutFormat.Measured { Dimension: Rasm.UI.Editing.Quantities.Dimension.Physical { Of: var unit, Places: var places } } => new rasm_rhino_format {
                kind = rasm_rhino_format_kind.number,
                factor = UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(unit).ConversionFromBase.Evaluate(1d).ToDouble(),
                dimension = 1,
                digits = places.IfNone(-1),
                suffix = Lowered(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(unit), CultureInfo.CurrentCulture)),
            },
            ReadoutFormat.Split { Pieces: var pieces } => Split(pieces),
            ReadoutFormat.Named { Labels: var labels } => new rasm_rhino_format { kind = rasm_rhino_format_kind.item, factor = 1d, dimension = 1, digits = -1, items = _texts.Add(labels, Lowered) },
        });

    private rasm_rhino_format Split(Seq<SplitPiece> pieces)
        => new() {
            kind = rasm_rhino_format_kind.split,
            factor = 1d,
            dimension = 1,
            digits = -1,
            pieces = _pieces.Add(pieces, piece => new rasm_rhino_piece { radix = piece.Radix, separator = Lowered(piece.Separator), padding = piece.Padding }),
        };

    private rasm_rhino_range Lowered(Readout readout)
        => _readoutRuns.Add(readout.Runs, run => run switch {
            ReadoutRun.Text { Content: var content } => new rasm_rhino_readout_run { kind = rasm_rhino_readout_kind.text, text = Lowered(content) },
            ReadoutRun.Value { Of: var value, Format: var format } => new rasm_rhino_readout_run { kind = rasm_rhino_readout_kind.value, value = Lowered(value), format = Lowered(format) },
            ReadoutRun.Displacement => new rasm_rhino_readout_run { kind = rasm_rhino_readout_kind.displacement },
        });

    // --- [PARTS]

    private rasm_rhino_part Lowered((WidgetPart Part, uint Style, uint Readout, uint Label, uint Candidate) laid, StyleEnvironment environment, Func<DisplayImage, rasm_rhino_handle> image)
        => Framed(laid.Part.Frame) with {
            shown = laid.Part.Shown.Map(Lowered).IfNone(s_whole),
            repeat = laid.Part.Repeat.Map(held => Lowered(held.Count)).IfNone(s_whole),
            repeat_offset = laid.Part.Repeat.Map(held => Lowered(held.Offset)).IfNone(default(rasm_rhino_place)),
            repeat_rotation = laid.Part.Repeat.Map(held => Lowered(held.Rotation)).IfNone(default(rasm_rhino_scalar)),
            input = Lowered(laid.Part.Input, laid.Candidate),
            primitives = _primitives.Each(laid.Part.Primitives, primitive => Lowered(primitive, laid.Label, environment, image).Iter(row => _primitives.Add(row))),
            motions = _motions.Add(laid.Part.Motions, Lowered),
            readout = laid.Part.Readout.Map(Lowered).IfNone(default(rasm_rhino_range)),
            tooltip = (laid.Part.Tooltip | laid.Part.Input.Held.Map(static held => held.Name)).Map(Lowered).IfNone(default(rasm_rhino_range)),
            step = Indexed(laid.Part.Step | laid.Part.Input.Held, First),
            secondary = Indexed(laid.Part.Secondary, Edited),
            group = Index(laid.Part.Group.IfNone(laid.Part)),
            style = laid.Style,
            readout_style = laid.Readout,
            flags = laid.Part.Enabled ? rasm_rhino_part_flags.none : rasm_rhino_part_flags.disabled,
        };

    private rasm_rhino_part Framed(PartFrame frame)
        => frame switch {
            PartFrame.Model { Plane: var plane } => new rasm_rhino_part { frame_kind = rasm_rhino_frame_kind.model, frame = plane, origin = At(plane.Origin) },
            PartFrame.Sized { Plane: var plane } => new rasm_rhino_part { frame_kind = rasm_rhino_frame_kind.sized, frame = plane, origin = At(plane.Origin) },
            PartFrame.Facing { Origin: var origin } => new rasm_rhino_part { frame_kind = rasm_rhino_frame_kind.facing, frame = Plane.WorldXY, origin = Lowered(origin) },
        };

    private rasm_rhino_input Lowered(PartInput input, uint candidate)
        => input switch {
            PartInput.Passive => new rasm_rhino_input { kind = rasm_rhino_input_kind.passive },
            PartInput.Press { Run: var run } => new rasm_rhino_input { kind = rasm_rhino_input_kind.press, edit = Edited(run) },
            PartInput.Choose { Of: var bound, Value: var value } => new rasm_rhino_input { kind = rasm_rhino_input_kind.choose, component = First(bound), choice = value },
            PartInput.Hold { Drag: var drag } => new rasm_rhino_input { kind = rasm_rhino_input_kind.hold, drag = _drags.Add(Lowered(drag)) },
            PartInput.Enclose { Members: var members } => new rasm_rhino_input {
                kind = rasm_rhino_input_kind.enclose,
                joins = _joins.Add(members, member => new rasm_rhino_join { when = s_whole, component = First(member.Flag) }),
                places = Lowered(members, member => Lowered(member.At)),
            },
            PartInput.Carry { Drop: var drop, Onto: var onto } => new rasm_rhino_input { kind = rasm_rhino_input_kind.carry, edit = Edited(drop), onto = onto, candidate_style = candidate },
        };

    // --- [MOTIONS]

    private rasm_rhino_motion Lowered(Motion motion)
        => (motion switch {
            Motion.Translate { By: var by, Plane: var plane, Axes: var axes } => Moved(rasm_rhino_motion_kind.translate, by, plane, axes),
            Motion.Rotate { By: var by, Plane: var plane, Axes: var axes } => Moved(rasm_rhino_motion_kind.rotate, by, plane, axes),
            Motion.Scale { By: var by, Plane: var plane, Axes: var axes } => Moved(rasm_rhino_motion_kind.scale, by, plane, axes),
            Motion.Along { By: var by, Rail: var rail } => new rasm_rhino_motion {
                kind = rasm_rhino_motion_kind.along,
                plane = Plane.WorldXY,
                components = Run(by),
                rail = Lowered(rail),
            },
        }) with {
            origin = motion.Origin.Match(Some: Lowered, None: () => At(motion.Frame.Origin)),
            spans = Lowered(motion.Spans),
            flags = (motion is Motion.Along { FollowsTangent: true } ? rasm_rhino_motion_flags.follows_tangent : rasm_rhino_motion_flags.none)
                | (motion.GripFrame ? rasm_rhino_motion_flags.grip_frame : rasm_rhino_motion_flags.none),
        };

    private rasm_rhino_motion Moved(rasm_rhino_motion_kind kind, Bound by, Plane plane, Axes axes) => new() { kind = kind, plane = plane, axes = axes.Mask, components = Run(by) };

    private uint Lowered(Rail rail)
        => _railed.TryGetValue(rail, out uint at) ? at
        : _railed[rail] = _rails.Add(rail.Shape.Match(
                Left: curve => new rasm_rhino_rail { geometry = Crossed(curve) },
                Right: path => new rasm_rhino_rail { places = Lowered(path.Through, Lowered), degree = path.Degree })
            with {
            from = Lowered(rail.From),
            to = Lowered(rail.To),
            flags = (rail.ByLength ? rasm_rhino_rail_flags.by_length : rasm_rhino_rail_flags.none) | Settled(rail.Scaling switch {
                Rasm.UI.Editing.Quantities.ScaleCurve.Linear => Fin.Succ(rasm_rhino_rail_flags.none),
                Rasm.UI.Editing.Quantities.ScaleCurve.Log => rasm_rhino_rail_flags.logarithmic,
                Rasm.UI.Editing.Quantities.ScaleCurve.SymmetricLog or Rasm.UI.Editing.Quantities.ScaleCurve.Power or Rasm.UI.Editing.Quantities.ScaleCurve.Periodic
                    => Fault.Of(RhinoReason.Unsupported, rail.Scaling),
            }),
        });

    // --- [DRAGS]

    private rasm_rhino_drag Lowered(Drag drag)
        => new() {
            constraint = drag.Guide.LowerConstraint(Crossed),
            draw_bounds = drag.Guide.DrawBounds.IfNone(default(BoundingBox)),
            base_object = drag.Guide.BaseReference,
            @base = Lowered(drag.Base.ToSeq(), Lowered),
            distance = Indexed(drag.Distance, distance => _scalars.Add(new rasm_rhino_scalar { constant = distance })),
            motions = _motions.Add(drag.Motions, Lowered),
            limits = Lowered(drag.Limits),
            joins = _joins.Add(drag.Joins, join => new rasm_rhino_join { when = Lowered(join.When), component = First(join.Of) }),
            snaps = Lowered(drag.Snaps),
            snap_points = Lowered(drag.SnapPoints, At),
            snap_curves = _snapCurves.Add(drag.SnapCurves, curve => new rasm_rhino_snap_curve {
                rail = Lowered(curve.Rail),
                extent = curve.Extent.Lowered,
                flags = (rasm_rhino_snap_curve_flags)curve.Snaps,
                inference = (rasm_rhino_inference_flags)curve.Inference,
            }),
            construction_points = Lowered(drag.ConstructionPoints, At),
            previews = _objects.Add(drag.Previews.AsSpan()),
            pressure = Indexed(drag.Pressure, First),
            elevator = (int)drag.Guide.Elevator,
            flags = drag.Guide.Flags,
            excluded = drag.Guide.ExcludedObject,
        };

    // --- [PRIMITIVES]

    private Seq<rasm_rhino_primitive> Lowered(Primitive primitive, uint label, StyleEnvironment environment, Func<DisplayImage, rasm_rhino_handle> image)
        => primitive switch {
            Primitive.Geometry { Value: Point point } => [Point(At(point.Location))],
            Primitive.Geometry { Value: var geometry, Fill: var fill, Texture: var texture } => [new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.geometry,
                fill = Lowered(fill, environment),
                data = new() { geometry = new() { geometry = Crossed(geometry), texture = texture.Map(Lowered).IfNone(default(rasm_rhino_range)) } },
            }],
            Primitive.Built { Identity: var identity } => Failing(Fault.Of(RhinoReason.Missing, identity), Seq<rasm_rhino_primitive>()),
            Primitive.Sector sector => [new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.sector,
                fill = Lowered(sector.Fill, environment),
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
            Primitive.Path { Through: [var at] } => [Point(Lowered(at))],
            Primitive.Path path => [new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.path,
                fill = Lowered(path.Fill, environment),
                data = new() {
                    path = new() {
                        places = Lowered(path.Through, Lowered),
                        degree = path.Degree,
                        start_arrow = path.Start,
                        end_arrow = path.End,
                        flags = (path.Interpolated ? rasm_rhino_path_flags.interpolated : rasm_rhino_path_flags.none) | (path.Closed ? rasm_rhino_path_flags.closed : rasm_rhino_path_flags.none),
                    },
                },
            }],
            Primitive.Samples { Values: var values, Across: var across, Along: var along } => [new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.path,
                data = new() { path = new() { samples = _scalars.Add(values, static value => new rasm_rhino_scalar { constant = value }), spans = Lowered(Seq(across, along)), degree = 1 } },
            }],
            Primitive.Ruler ruler => [new rasm_rhino_primitive { kind = rasm_rhino_primitive_kind.ruler, data = new() { ruler = Lowered(ruler, label) } }],
            Primitive.Shape { Form: var form, Unit: var unit, Sweep: var sweep } => [new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.shape,
                data = new() {
                    shape = form.Lowered with {
                        unit = unit,
                        sweep = sweep.Map(static held => new rasm_rhino_sweep {
                            horizontal = held.Horizontal,
                            vertical = held.Vertical,
                            latitudes = held.Latitudes,
                            longitudes = held.Longitudes,
                            latitude_highlight = held.LatitudeHighlight.IfNone(0),
                            longitude_highlight = held.LongitudeHighlight.IfNone(0),
                        }).IfNone(default(rasm_rhino_sweep)),
                    },
                },
            }],
            Primitive.Label held => [Labeled(held.Readout, Lowered(held.At), held.Along, held.Offset, held.Priority, held.Horizontal, held.Vertical)],
            Primitive.Image { Of: var of, At: var at, Width: var width, Height: var height } => [new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.image,
                data = new() { image = new() { image = image(of), at = Lowered(at), width = Lowered(width), height = Lowered(height) } },
            }],
            Primitive.Object { Id: var id } => [new rasm_rhino_primitive { kind = rasm_rhino_primitive_kind.@object, data = new() { @object = id } }],
            Primitive.Grip { At: var at, Dot: var dot, Direction: var direction } => Seq(Point(Lowered(at)))
                + dot.Map(text => Labeled(text, Lowered(at), None, Vector2d.Zero, 0, TextHorizontalAlignment.Center, TextVerticalAlignment.Middle)).ToSeq()
                + direction.Map(mark => new rasm_rhino_primitive {
                    kind = rasm_rhino_primitive_kind.path,
                    data = new() {
                        path = new() {
                            places = Lowered(Seq(at, at + mark.Along * mark.Length.IfNone(1f)), Lowered),
                            degree = 1,
                            start_arrow = mark.OneWay ? DimensionStyle.ArrowType.None : DimensionStyle.ArrowType.SolidTriangle,
                            end_arrow = DimensionStyle.ArrowType.SolidTriangle,
                        },
                    },
                }).ToSeq(),
            CameraPicture => [],
        };

    private rasm_rhino_primitive Labeled(Readout readout, rasm_rhino_place at, Option<Vector3d> along, Vector2d offset, int priority, TextHorizontalAlignment horizontal, TextVerticalAlignment vertical)
        => new() {
            kind = rasm_rhino_primitive_kind.label,
            data = new() {
                label = new() {
                    at = at,
                    readout = Lowered(readout),
                    along = Lowered(along.ToSeq(), static held => At((Point3d)held)),
                    offset = offset,
                    priority = priority,
                    horizontal = horizontal,
                    vertical = vertical,
                },
            },
        };

    private static rasm_rhino_primitive Point(rasm_rhino_place at) => new() { kind = rasm_rhino_primitive_kind.point, data = new() { point = at } };

    private rasm_rhino_range Lowered(Option<Gradient> fill, StyleEnvironment environment) => Indexed(fill, gradient => _gradients.Add(Fill(gradient, environment)));

    private rasm_rhino_graduation Lowered(Graduation graduation)
        => new() { step = graduation.Step, marks = Lowered(graduation.Marks), divisions = (uint)graduation.Divisions, format = Lowered(graduation.Format) };

    private rasm_rhino_ruler Lowered(Primitive.Ruler ruler, uint label) {
        (Scalar from, Scalar to) = ruler.Drawn.IfNone((ruler.Rail.From, ruler.Rail.To));
        (Plane plane, rasm_rhino_ruler_flags faces) = ruler.Facing switch {
            RulerFacing.View => (Plane.WorldXY, rasm_rhino_ruler_flags.none),
            RulerFacing.Normal => (Plane.WorldXY, rasm_rhino_ruler_flags.faces_normal),
            RulerFacing.In { Plane: var held } => (held, rasm_rhino_ruler_flags.faces_plane),
        };
        return new() {
            plane = plane,
            drawn_from = Lowered(from),
            drawn_to = Lowered(to),
            graduations = _graduations.Add(ruler.Graduations, Lowered),
            rail = Lowered(ruler.Rail),
            label_style = label,
            spacing = ruler.Spacing,
            major = ruler.Major,
            medium = ruler.Medium,
            minor = ruler.Minor,
            flags = faces
                | ruler.Side.Flags
                | (ruler.Labeled ? rasm_rhino_ruler_flags.labels : rasm_rhino_ruler_flags.none)
                | (ruler.AlignedLabels ? rasm_rhino_ruler_flags.aligned_labels : rasm_rhino_ruler_flags.none)
                | (ruler.Snaps ? rasm_rhino_ruler_flags.snaps : rasm_rhino_ruler_flags.none),
        };
    }

    // --- [STYLES]

    private static readonly ImmutableArray<(rasm_rhino_style_state State, Option<WidgetStyleState> Of)> s_entered =
        [.. Enum.GetValues<rasm_rhino_style_state>().Select(static state => (state, toSeq(WidgetStyleState.Items).Find(held => held.Lowered == state)))];

    private (rasm_rhino_style Shown, rasm_rhino_style Alternate) Style(WidgetStyle style, StyleEnvironment environment) {
        WidgetStyle idle = style with { States = [] };
        (rasm_rhino_paint preview, rasm_rhino_paint alternatePreview) = Paint(style.Preview, idle: None, environment, environment.Floor(4.5d), opaque: false);
        (rasm_rhino_state_style Shown, rasm_rhino_state_style Alternate) resting = Surface(idle, idle, marked: false, environment);
        rasm_rhino_style lowered = new() {
            preview = preview,
            shadow = style.Shadow.Bind(cast => environment.Shadows.Find((cast.Blur, cast.Alpha, style.Corners.IfNone(default(Corners))))
                .Map(image => new rasm_rhino_shadow { image = image, offset = cast.Offset, blur = cast.Blur })).IfNone(default(rasm_rhino_shadow)),
            font = Lowered((
                style.Face.IfNone(environment.Face),
                style.Weight.IfNone(Font.FontWeight.Normal),
                style.Slant.IfNone(Font.FontStyle.Upright),
                style.Stretch.IfNone(Font.FontStretch.Medium))),
            inset = style.Inset.IfNone(Vector2d.Zero),
            fade = style.Fade.IfNone(default(Interval)),
            gap = style.Gap.IfNone(0d),
            pickbox_radius = style.PickboxRadius.IfNone(environment.PickboxRadius),
            occluded_opacity = style.OccludedOpacity.IfNone(0d),
            inactive_opacity = style.InactiveOpacity.IfNone(1d),
            inactive_width = style.InactiveWidth.IfNone(1d),
            ghosted_opacity = style.GhostedOpacity.IfNone(0d),
            tracking = style.Tracking.IfNone(0d),
            point_style = style.Point.IfNone(PointStyle.Simple),
            flags = style.Uppercase.IfNone(noneValue: false) ? rasm_rhino_style_flags.uppercase : rasm_rhino_style_flags.none,
        };
        rasm_rhino_style alternate = lowered with { preview = alternatePreview };
        ImmutableArray<(rasm_rhino_state_style Shown, rasm_rhino_state_style Alternate)> states = ImmutableArray.CreateRange(s_entered, row => (
            Own: row.Of.Bind(style.States.Find),
            Marked: environment.Choices.Contains(DisplayChoice.WithoutColor) && row.State is rasm_rhino_style_state.hover or rasm_rhino_style_state.pressed or rasm_rhino_style_state.selected) switch {
                ( { IsNone: true }, false) => resting,
                var (own, marked) => Surface(idle, own.Map(idle.Combine).IfNone(idle), marked, environment),
            });
        ImmutableArray.CreateRange(states, static state => state.Shown).AsSpan().CopyTo(lowered.states);
        ImmutableArray.CreateRange(states, static state => state.Alternate).AsSpan().CopyTo(alternate.states);
        return (lowered, alternate);
    }

    private rasm_rhino_gradient Fill(Gradient gradient, StyleEnvironment environment)
        => new() {
            from = Lowered(gradient.From),
            to = Lowered(gradient.To),
            repeat = Lowered(gradient.Repeat),
            stops = StopRows(gradient.Stops, environment, environment.Floor(4.5d), opaque: false).Shown,
            type = gradient.Type,
        };

    private (rasm_rhino_state_style Shown, rasm_rhino_state_style Alternate) Surface(WidgetStyle idle, WidgetStyle state, bool marked, StyleEnvironment environment) {
        (rasm_rhino_paint fill, rasm_rhino_paint alternateFill) = Paint(state.Fill, idle.Fill, environment, environment.Floor(4.5d), environment.Solid && state.Ink.IsSome);
        (rasm_rhino_paint stroke, rasm_rhino_paint alternateStroke) = Paint(state.Stroke, idle.Stroke, environment, environment.Floor(4.5d), opaque: false);
        (rasm_rhino_paint ink, rasm_rhino_paint alternateInk) = Paint(state.Ink, idle.Ink, environment, environment.Floor(7d), opaque: false);
        (rasm_rhino_paint halo, rasm_rhino_paint alternateHalo) = Paint(marked ? state.Halo | Some<WidgetPaint>(WidgetStyleSheet.GroundHalo) : state.Halo, idle.Halo, environment, environment.Floor(4.5d), opaque: false);
        rasm_rhino_state_style shown = Cornered(new rasm_rhino_state_style {
            fill = fill,
            stroke = stroke,
            ink = ink,
            halo = halo,
            width = Lowered(state.Width.IfNone(0d) * double.Max(state.WidthFactor.IfNone(1d), marked ? 1.5d : 0d) + environment.Floor(0.5d)),
            opacity = Lowered(state.Opacity.Map(stated => environment.Solid && stated is Scalar.Constant { Amount: > 0d and < 1d } ? 1d : stated).IfNone(1d)),
            extent = Lowered(state.Extent.IfNone(0d)),
            inner = Lowered(state.Inner.IfNone(0d)),
            font_size = Lowered(state.FontSize.IfNone(0d)),
            transition = state.Transition.Map(timing => Settled(Motion.Timed(timing, environment.Choices.Contains(DisplayChoice.LessMotion)))).IfNone(default(rasm_rhino_transition)),
            halo_width = state.HaloWidth.IfNone(marked ? 1d : 0d) + environment.Floor(0.5d),
            dash_on = state.Dash.Map(static dash => dash.On).IfNone(0d),
            dash_off = state.Dash.Map(static dash => dash.Off).IfNone(0d),
        }, state.Corners.IfNone(default(Corners)));
        return (shown, shown with { fill = alternateFill, stroke = alternateStroke, ink = alternateInk, halo = alternateHalo });
    }

    private static rasm_rhino_state_style Cornered(rasm_rhino_state_style row, Corners corners) {
        ReadOnlySpan<float> radii = [corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft];
        radii.CopyTo(row.corners);
        return row;
    }

    private (rasm_rhino_paint Shown, rasm_rhino_paint Alternate) Paint(Option<WidgetPaint> paint, Option<WidgetPaint> idle, StyleEnvironment environment, double floor, bool opaque)
        => paint.Map(held => held switch {
            WidgetPaint.Fixed { Color: var color } => Each(Colors(color, environment, floor, opaque), default(rasm_rhino_paint), static (row, lowered) => row with { color = lowered }),
            WidgetPaint.Hsv hsv => Shared(new rasm_rhino_paint { color_components = Hued(hsv) }),
            WidgetPaint.Ramp { At: var at, Stops: var stops } => Each(StopRows(stops, environment, floor, opaque), new rasm_rhino_paint { at = Lowered(at) }, static (row, rows) => row with { stops = rows }),
            WidgetPaint.Shifted { By: var by } => Paint(Settled(idle.Traverse(prior => by.FoldM(prior, static (current, modifier) => current.Modified(modifier)).As()).As()), idle: None, environment, floor, opaque),
        }).IfNone(default((rasm_rhino_paint Shown, rasm_rhino_paint Alternate)));

    private (rasm_rhino_color Shown, rasm_rhino_color Alternate) Colors(ColorBinding binding, StyleEnvironment environment, double floor, bool opaque)
        => (Settled(environment.Color(binding, environment.Grounds.Shown, floor, opaque)), Settled(environment.Color(binding, environment.Grounds.Alternate, floor, opaque)));

    private (rasm_rhino_range Shown, rasm_rhino_range Alternate) StopRows(Seq<GradientStop> stops, StyleEnvironment environment, double floor, bool opaque) {
        (rasm_rhino_stop Shown, rasm_rhino_stop Alternate)[] rows = [.. stops.AsEnumerable().Select(stop => stop.Color.Match(
            Left: binding => Each(Colors(binding, environment, floor, opaque), new rasm_rhino_stop { position = Lowered(stop.Position) }, static (row, color) => row with { color = color }),
            Right: hsv => Shared(new rasm_rhino_stop { position = Lowered(stop.Position), color_components = Hued(hsv) })))];
        rasm_rhino_range lowered = _stops.Add(System.Array.ConvertAll(rows, static row => row.Shown));
        return (lowered, System.Array.TrueForAll(rows, static row => row.Shown.color.argb == row.Alternate.color.argb)
            ? lowered
            : _stops.Add(System.Array.ConvertAll(rows, static row => row.Alternate)));
    }

    private rasm_rhino_range Hued(WidgetPaint.Hsv paint) => _scalars.Add(Seq(paint.Hue, paint.Saturation, paint.Value, paint.Alpha), Lowered);

    private static (TRow Shown, TRow Alternate) Shared<TRow>(TRow row) => (row, row);

    private static (TRow Shown, TRow Alternate) Each<T, TRow>((T Shown, T Alternate) pair, TRow row, Func<TRow, T, TRow> write)
        => (write(row, pair.Shown), write(row, pair.Alternate));

    // --- [GEOMETRY]

    private uint Crossed(GeometryBase geometry) {
        int at = _crossings.IndexOf(geometry);
        _ = at >= 0 || _crossings.TryAdd(geometry, (Interop.NativeGeometryConstPointer(geometry), geometry.DataCRC(0u) switch {
            var crc when crc is not 0u || geometry.DataCRC(1u) is not 1u => Some(crc),
            _ => None,
        }));
        return (uint)(at >= 0 ? at : _crossings.Count - 1);
    }

    // --- [CROSSING]

    public bool Shaped(DisplayList other)
        => Pool.Equal(in _header, in other._header)
        && _crossings.Count == other._crossings.Count
        && _crossings.Zip(other._crossings).All(static pair => ReferenceEquals(pair.First.Key, pair.Second.Key) && pair.First.Value.Crc.IsSome && pair.First.Value.Crc == pair.Second.Value.Crc)
        && Shapes.Zip(other.Shapes).All(static pair => pair.First.Same(pair.Second));

    public rasm_rhino_status Add(rasm_rhino_session* session, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* list) {
        rasm_rhino_display_list rows = Headed(None);
        rasm_rhino_status status = HostNative.rasm_rhino_display_list_add(session, &rows, callbacks, list);
        GC.KeepAlive(this);
        return status;
    }

    public rasm_rhino_status Define(rasm_rhino_session* session, rasm_rhino_handle list, DisplayList prior, bool animate)
        => (Shaped(prior), _values.Rows.SequenceEqual(prior._values.Rows), animate) switch {
            (false, _, _) => Defined(session, list, prior),
            (true, true, _) => rasm_rhino_status.done,
            (true, false, true) => SetValues(session, list, _values.Rows, Transition),
            (true, false, false) => SetValues(session, list, _values.Rows, default),
        };

    private rasm_rhino_status Defined(rasm_rhino_session* session, rasm_rhino_handle list, DisplayList prior) {
        rasm_rhino_display_list rows = Headed(Some(prior));
        rasm_rhino_status status = HostNative.rasm_rhino_display_list_define(session, list, &rows);
        GC.KeepAlive(this);
        return status;
    }

    private rasm_rhino_display_list Headed(Option<DisplayList> prior) {
        _geometries.Rewritten([.. _crossings.Select((crossing, at) => prior.Exists(held => at < held._crossings.Count
            && ReferenceEquals(held._crossings.GetAt(at).Key, crossing.Key)
            && crossing.Value.Crc.IsSome
            && held._crossings.GetAt(at).Value.Crc == crossing.Value.Crc) ? 0 : crossing.Value.Pointer)]);
        rasm_rhino_display_list rows = _header;
        System.Array.ConvertAll(All, static pool => pool.Native).CopyTo(rows.pools);
        return rows;
    }

    public static rasm_rhino_status SetValues(rasm_rhino_session* session, rasm_rhino_handle list, ReadOnlySpan<double> values, rasm_rhino_transition transition) {
        fixed (double* data = values)
            return HostNative.rasm_rhino_display_list_values_set(session, list, 0u, data, (nuint)values.Length, transition);
    }

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open<TState>(
        WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, Option<CustomObjectDefinition<TState>> objects) where TState : notnull
        => Products.Owned(
                from scope in IO.env
                from peer in IO.lift(() => new WidgetPeer<TState>(source, document, defined, objects, scope))
                from shown in peer.Added
                from attached in peer.Attached
                from watched in peer.Watched
                select (shown, peer.Refreshed))
            .Map(static owned => owned.Value);

    public void Dispose() => System.Array.ForEach(All, static pool => pool.Clear());
}

[SupportedOSPlatform("macos")]
internal abstract unsafe class WidgetPeer : IDisposable {
    internal abstract IO<rasm_rhino_status> On(rasm_rhino_display_event raised);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    protected static rasm_rhino_status Raised(void* context, rasm_rhino_display_event* raised) => Native.Dispatch<WidgetPeer>(context, peer => Session.Run(peer.On(*raised)));

    public abstract void Dispose();

    // --- [ENVIRONMENT]

    private static readonly Func<bool, Unicolour> s_grounds =
        memoUnsafe<bool, Unicolour>(static dark => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(dark).ViewportBackgroundColor));

    private static readonly System.Collections.Concurrent.ConcurrentDictionary<(double Blur, double Alpha, Corners Corners, double Scale), Lazy<DisplayImage.Pixels>> s_shadows = [];

    protected static IO<StyleEnvironment> Environment(Option<Rasm.UI.Styling.SolvedTheme> theme)
        => RhinoTheme.HostPalette.Bind(palette => IO.lift(() => palette.Find(RhinoTheme.ViewportBackground).ToFin(Fault.Of(RhinoReason.Missing, RhinoTheme.ViewportBackground)).Map(view => new StyleEnvironment(
            key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)),
            view,
            s_grounds(!ColorModifier.IsDark(view)),
            theme.Map(static held => held.Host.Choices).IfNone(HashSet<DisplayChoice>()),
            ModelAidSettings.MousePickboxRadius,
            AppearanceSettings.DefaultFontFaceName))));

    protected static IO<Seq<((double Blur, double Alpha, Corners Corners) Key, DisplayImage Image)>> Shadows(Seq<WidgetStyle> styles, StyleEnvironment environment)
        => toSeq(styles.AsEnumerable().SelectMany(static style => style.Shadow.Map(cast => (cast.Blur, cast.Alpha, Corners: style.Corners.IfNone(default(Corners)))).AsEnumerable()).Distinct().ToArray()) switch {
            { IsEmpty: true } => IO.pure(Seq<((double, double, Corners), DisplayImage)>()),
            _ when environment.Choices.Contains(DisplayChoice.LessTransparency) => IO.pure(Seq<((double, double, Corners), DisplayImage)>()),
            var cast => from scale in IO.lift(static () => (double)NSScreen.Screens.Max(static screen => screen.BackingScaleFactor))
                        select cast.Map(key => (key, (DisplayImage)s_shadows.GetOrAdd((key.Blur, key.Alpha, key.Corners, scale), static held => new Lazy<DisplayImage.Pixels>(() => Blurred(held.Blur, held.Alpha, held.Corners, held.Scale))).Value)),
        };

    private static DisplayImage.Pixels Blurred(double blur, double alpha, Corners corners, double scale) {
        double corner = double.Max(double.Max(corners.TopLeft, corners.TopRight), double.Max(corners.BottomRight, corners.BottomLeft));
        int slice = (int)double.Ceiling((blur + corner) * scale);
        int side = 2 * slice + 1;
        NFloat round = (NFloat)(corner * scale);
        double edge = slice - round;
        double reach = side + 6d * blur * scale;
        double away = 2d * side + reach;
        byte[] pixels = new byte[side * side * 4];
        using CGColorSpace? space = CGColorSpace.CreateSrgb();
        using CGBitmapContext context = new(pixels, side, side, 8, side * 4, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little);
        using NSColor shadow = NSColor.Shadow.ColorWithAlphaComponent((NFloat)alpha);
        Seq((false, false), (true, false), (false, true), (true, true)).Iter(quadrant => {
            (bool right, bool far) = quadrant;
            using CGPath shape = new();
            shape.AddRoundedRect(new CGRect((right ? side - edge - reach : edge) + away, far ? side - edge - reach : edge, reach, reach), round, round);
            context.SaveState();
            context.ClipToRect(new CGRect(right ? slice + 1d : 0d, far ? slice + 1d : 0d, right ? slice : slice + 1d, far ? slice : slice + 1d));
            context.SetShadow(new CGSize(-away, 0d), (NFloat)(blur * scale), shadow.CGColor);
            context.AddPath(shape);
            context.FillPath();
            context.RestoreState();
        });
        return new DisplayImage.Pixels(pixels, new System.Drawing.Size(side, side));
    }

    protected static bool Declined(Error error)
        => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Declined);
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class WidgetPeer<TState>(
    WidgetSource<TState>.State source,
    RhinoDoc document,
    IO<(Widget Widget, WidgetState<TState> State)> defined,
    Option<CustomObjectDefinition<TState>> objects,
    EnvIO scope) : WidgetPeer where TState : notnull {

    // --- [STATE]

    private readonly Atom<Option<DisplayList>> _shown = Atom(Option<DisplayList>.None);
    private readonly Atom<rasm_rhino_handle> _handle = Atom(default(rasm_rhino_handle));
    private readonly Atom<LanguageExt.HashSet<Key>> _pressed = Atom(HashSet<Key>());
    private readonly Ref<HashMap<DisplayImage, Owned<rasm_rhino_handle>>> _images = Ref(HashMap<DisplayImage, Owned<rasm_rhino_handle>>());
    private readonly Ref<Option<Owned<Seq<rasm_rhino_handle>>>> _attached = Ref(Option<Owned<Seq<rasm_rhino_handle>>>.None);

    private IO<DisplayList> Shown => IO.lift(() => _shown.Value.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))));

    internal ShownWidget Widget
        => new(Native.Call<BoundingBox>(typeof(TState), (session, bounds) => HostNative.rasm_rhino_display_list_bounds_read(session, _handle.Value, bounds)), WidgetNeeds.None) {
            Handle = _handle.Value,
            Targets = defined.Map(static held => held.Widget.Targets(ScalarScope.Resting(static (_, _) => false, KeyModifiers.None, 1d))),
            Pressed = (doc, _) => Native.Call<Unit>(typeof(TState), (session, _) => HostNative.rasm_rhino_display_list_drag(session, _handle.Value, doc.RuntimeSerialNumber))
                | @catch(Declined, static _ => unitIO),
        };

    // --- [LIFECYCLE]

    internal IO<ShownWidget> Added
        => from first in Lowering
           from registered in Native.Register(typeof(TState), this, (session, context, list) => first.Add(session, new rasm_rhino_display_callbacks { @on = &Raised, released = &Native.Released, context = context }, list))
           from held in _handle.SwapIO(_ => registered)
           from installed in _shown.SwapIO(_ => Some(first))
           select Widget;

    internal IO<Unit> Refreshed
        => (from fresh in Lowering
            from prior in Shown
            from defined in Native.Call<Unit>(typeof(TState), (session, _) => fresh.Define(session, _handle.Value, prior, animate: _pressed.Value.IsEmpty))
            from installed in _shown.SwapIO(_ => Some(fresh))
            from released in IO.lift(prior.Dispose)
            select unit).OnMainThread;

    public override void Dispose() => _shown.Swap(static _ => None).Iter(static list => list.Dispose());

    // --- [LOWERING]

    private IO<DisplayList> Lowering
        => from held in defined
           from presence in source.Presence
           from environment in Environment(held.State.Theme)
           from shadows in Shadows(held.Widget.Styles, environment)
           let images = toSeq(held.Widget.Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as Primitive.Image)).Map(static image => image.Of)
               .Concat(shadows.Map(static shadow => shadow.Image)).Distinct())
           from handles in images.Traverse(image => _images.Value.Find(image)
                   .Match(Some: static owned => IO.pure(owned.Value), None: () => Products.Replace(_images, image, image.Added))
                   .Map(handle => (Image: image, Handle: handle)))
               .As()
           from trimmed in toSeq(_images.Value.Keys).Filter(image => !images.Exists(held => held == image)).Traverse(image => Products.Clear(_images, image)).As()
           let lookup = toHashMap(handles.Map(static row => (row.Image, row.Handle)))
           let renewed = environment.Renewed(toHashMap(shadows.Map(shadow => (shadow.Key, lookup.Find(shadow.Image).IfNone(default(rasm_rhino_handle))))))
           let list = new DisplayList()
           from lowered in IO.lift(list.Lowered(held.Widget, presence, source.Residence, Stated(held.State), renewed, document, image => lookup.Find(image).IfNone(default(rasm_rhino_handle))))
           select list;

    private rasm_rhino_presence_flags Stated(WidgetState<TState> state) => source.Follows || state.Observed ? rasm_rhino_presence_flags.follows : rasm_rhino_presence_flags.none;

    // --- [HOSTS]

    internal IO<Unit> Attached
        => source.Residence is Residence.Drawn
            ? unitIO
            : Products.Replace(_attached, Ports.Bind(ports => ports.Traverse(port => Native.Acquire(source.Residence, (session, attached) => Hosted(session, port, attached))).As())).Scoped(Some(scope)).Map(static _ => unit);

    private IO<Seq<Guid>> Ports
        => source.Residence switch {
            Residence.Overlay { View: ViewScope.One { Target: var target } } => Viewports.With(document, target, static held => IO.pure(Seq(held.Viewport.Id))),
            Residence.Overlay { View: ViewScope.Active } => IO.lift(() => Optional(document.Views.ActiveView).Map(static view => view.ActiveViewportID).ToSeq()),
            Residence.Overlay { Viewports: { IsSome: true } views } => IO.lift(() => toSeq(document.Views.GetViewList(ViewTypeFilter.All)).Filter(view => views.Exists(shows => shows(view))).Map(static view => view.ActiveViewportID).Strict()),
            Residence.Overlay or Residence.DocumentObject or Residence.Unselectable or Residence.Grips or Residence.Drawn => IO.pure(Seq(Guid.Empty)),
        };

    private rasm_rhino_status Hosted(rasm_rhino_session* session, Guid viewport, rasm_rhino_handle* attached) {
        Seq<Guid> associated = source.Residence is Residence.DocumentObject { Associated: var held } ? held : [];
        fixed (Guid* pinned = associated.AsSpan()) {
            rasm_rhino_host host = source.Residence switch {
                Residence.Overlay overlay => new() {
                    kind = rasm_rhino_host_kind.overlay,
                    data = new() { overlay = new() { viewport = viewport, owner = overlay.Owner.IfNone(Guid.Empty), document = overlay.Document.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u) } },
                },
                Residence.DocumentObject placed => new() {
                    kind = rasm_rhino_host_kind.widget,
                    data = new() {
                        widget = new() {
                            associated = pinned,
                            associated_count = (nuint)associated.Count,
                            attributes = (void*)placed.Attributes.Map(static attributes => Native.ConstPointer(attributes)).IfNone(nint.Zero),
                            document = placed.Document.RuntimeSerialNumber,
                            follows = placed.MovesWithAssociated,
                        },
                    },
                },
                Residence.Unselectable phantom => new() { kind = rasm_rhino_host_kind.phantom, data = new() { phantom = phantom.Document.RuntimeSerialNumber } },
                Residence.Grips grips => new() { kind = rasm_rhino_host_kind.grips, data = new() { grips = new() { document = grips.Document.RuntimeSerialNumber, id = grips.Object } } },
                Residence.Drawn => default,
            };
            rasm_rhino_status status = HostNative.rasm_rhino_host_add(session, _handle.Value, &host, attached);
            GC.KeepAlive(source);
            return status;
        }
    }

    internal IO<Unit> Watched
        => source.Residence switch {
            Residence.DocumentObject => Opened.Within(_ => Detached),
            Residence.Unselectable => (Opened + DocumentEvents.UnitsChanged.In(document).Signal).Within(_ => Detached),
            Residence.Overlay { View: ViewScope.Active } => HostEvent.Of<ViewEventArgs>(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler).Within(_ => Attached),
            Residence.Overlay { Viewports.IsSome: true } => (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
                .Within(_ => Attached),
            Residence.Overlay or Residence.Grips or Residence.Drawn => unitIO,
        };

    private HostEvent<Unit> Opened => DocumentEvents.Opened.In(document).Choose(static opened => Conversions.Present(!opened.Merge && !opened.Reference, unit));

    private IO<Unit> Detached => Refreshed >> Attached;

    // --- [EVENTS]

    internal override IO<rasm_rhino_status> On(rasm_rhino_display_event raised)
        => IO.lift(Conversions.Known(raised.kind)).Bind(kind => kind switch {
            rasm_rhino_display_event_kind.moved => Written(ValuesOf(raised), EditPhase.Preview),
            rasm_rhino_display_event_kind.dropped => Written(ValuesOf(raised), EditPhase.Commit).Bind(status => Replaced(raised.replacement).Map(_ => status)),
            rasm_rhino_display_event_kind.ran => from shown in Shown
                                                 from edit in IO.lift(shown.Edit(raised.edit).ToFin(Fault.Of(RhinoReason.OutOfRange, raised.edit)))
                                                 from ran in edit.Ran(document, Conversions.Present(raised.@object.id).Map(id => new ObjRef(document, id, raised.component)), raised.point)
                                                 select rasm_rhino_status.done,
            rasm_rhino_display_event_kind.canceled => Canceled,
            rasm_rhino_display_event_kind.transforming => source.Responses.Transforming.Traverse(send => send(raised.xform)).As().Map(static _ => rasm_rhino_status.done),
            rasm_rhino_display_event_kind.transformed => source.Responses.Transformed.Match(
                Some: transform => source.Source.Write(new Commit<TState>(typeof(TState).Name, state => transform(state, raised.xform))).Map(static _ => rasm_rhino_status.done),
                None: static () => IO.pure(rasm_rhino_status.done)),
            rasm_rhino_display_event_kind.grips_deleted => source.Responses.GripsDeleted.Match(
                Some: remove => source.Source.Write(new Commit<TState>(typeof(TState).Name, state => remove(state, toSeq(new ReadOnlySpan<uint>(raised.parts, checked((int)raised.part_count)).ToArray()))))
                    .Bind(_ => Replaced(raised.replacement))
                    .Map(static _ => rasm_rhino_status.done),
                None: static () => IO.pure(rasm_rhino_status.declined)),
            rasm_rhino_display_event_kind.removed => source.Responses.Removed.Traverse(send => send(raised.@object.id)).As()
                .Ensuring(IO.lift(scope.Dispose))
                .Map(static _ => rasm_rhino_status.done),
            rasm_rhino_display_event_kind.detached => source.Responses.Detached.Traverse(send => send(raised.@object.id)).As()
                .Bind(_ => Detached)
                .Map(static _ => rasm_rhino_status.done),
        });

    private static double[] ValuesOf(rasm_rhino_display_event raised) => new ReadOnlySpan<double>(raised.values, checked((int)raised.value_count)).ToArray();

    private IO<rasm_rhino_status> Written(double[] values, EditPhase phase)
        => from shown in Shown
           let moved = shown.Bounds.Filter(row => !values.AsSpan((int)row.First, row.Codec.Count).SequenceEqual(shown.Values.Span.Slice((int)row.First, row.Codec.Count)))
           from pressed in _pressed.SwapIO(held => phase == EditPhase.Preview ? held.Union(moved.Map(static row => row.Bound.Key)) : HashSet<Key>())
           from writes in IO.lift(() => moved.Traverse(row => row.Codec.Written(row.Bound, values.AsSpan((int)row.First, row.Codec.Count), phase)).As())
           from written in writes.Traverse(static write => write).As()
           select rasm_rhino_status.done;

    private IO<rasm_rhino_status> Canceled
        => from shown in Shown
           from pressed in _pressed.ValueIO
           from cleared in _pressed.SwapIO(static _ => HashSet<Key>())
           from writes in IO.lift(() => shown.Bounds.Filter(row => pressed.Contains(row.Bound.Key))
               .Traverse(row => row.Codec.Written(row.Bound, shown.Values.Span.Slice((int)row.First, row.Codec.Count), EditPhase.Cancel)).As())
           from written in writes.Traverse(static write => write).As()
           select rasm_rhino_status.done;

    // --- [SHELLS]

    private IO<Unit> Replaced(void** replacement)
        => (objects, source.Residence, replacement is not null) switch {
            ( { IsSome: true } definition, Residence.Grips grips, true) => from states in source.Source.Read
                                                                           from state in IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))))
                                                                           from made in definition.Map(held => held.Construct(document, state)).IfNone(() => IO.fail<RhinoObject>(Fault.Of(RhinoReason.Missing, grips.Object)))
                                                                           from moved in IO.lift(() => Transferred(document.Objects, made, replacement)).OnMainThread
                                                                                   .Ensuring(IO.lift(() => OwnedPointer(made) is 0 ? unit : fun(made.Dispose)()))
                                                                           select moved,
            (_, Residence.Overlay or Residence.DocumentObject or Residence.Unselectable or Residence.Grips or Residence.Drawn, _) => unitIO,
        };

    private static Fin<Unit> Transferred(ObjectTable objects, RhinoObject made, void** replacement)
        => (OwnedPointer(made), made.RuntimeSerialNumber) switch {
            (not 0 and var native, > 0u and var serial) => Try.lift(fun(() => Track(objects, serial, made, native))).Run().BiMap(
                Succ: _ => {
                    ObjectSerial(made) = serial;
                    OwnedPointer(made) = 0;
                    *replacement = (void*)native;
                    return unit;
                },
                Fail: error => {
                    Optional(Tracked(objects))
                        .Filter(tracked => tracked.TryGetValue(serial, out RhinoObject? found) && ReferenceEquals(found, made))
                        .Iter(tracked => tracked.Remove(serial));
                    return error;
                }),
            _ => Fault.Of(RhinoReason.Invalid, made.GetType()),
        };

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "AddCustomObjectForTracking")]
    private static extern void Track(ObjectTable objects, uint serial, RhinoObject made, nint native);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_custom_objects")]
    private static extern ref SortedList<uint, RhinoObject>? Tracked(ObjectTable objects);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
    private static extern ref nint OwnedPointer(RhinoObject made);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_rhinoobject_serial_number")]
    private static extern ref uint ObjectSerial(RhinoObject made);
}
