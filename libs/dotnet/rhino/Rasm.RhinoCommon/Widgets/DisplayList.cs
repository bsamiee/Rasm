using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.UI.Numeric;
using Rhino.DocObjects;
using Rhino.Runtime;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record WidgetResources(Ref<HashMap<DisplayImage.Pixels, Owned<rasm_rhino_handle>>> Images, Atom<Option<StyleEnvironment>> Environment);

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
        Free(1)[0] = row;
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

    public void Reserve(int count) => Add(count, static (_, _) => { }, unit);
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class DisplayList(WidgetResources resources) : IDisposable {

    // --- [POOLS]

    private readonly Pool<rasm_rhino_component> _components = new(rasm_rhino_display_pool.components);
    private readonly Pool<rasm_rhino_operation> _operations = new(rasm_rhino_display_pool.operations);
    private readonly Pool<rasm_rhino_piece> _pieces = new(rasm_rhino_display_pool.pieces);
    private readonly Pool<rasm_rhino_format> _formats = new(rasm_rhino_display_pool.formats);
    private readonly Pool<rasm_rhino_graduation> _graduations = new(rasm_rhino_display_pool.graduations);
    private readonly Pool<rasm_rhino_gradient> _gradients = new(rasm_rhino_display_pool.gradients);
    private readonly Pool<rasm_rhino_style> _styles = new(rasm_rhino_display_pool.styles);
    private readonly Pool<rasm_rhino_readout_run> _readoutRuns = new(rasm_rhino_display_pool.readout_runs);
    private readonly Pool<rasm_rhino_rail> _rails = new(rasm_rhino_display_pool.rails);
    private readonly Pool<rasm_rhino_motion> _motions = new(rasm_rhino_display_pool.motions);
    private readonly Pool<rasm_rhino_join> _joins = new(rasm_rhino_display_pool.joins);
    private readonly Pool<rasm_rhino_drag> _drags = new(rasm_rhino_display_pool.drags);
    private readonly Pool<rasm_rhino_primitive> _primitives = new(rasm_rhino_display_pool.primitives);
    private readonly Pool<rasm_rhino_part> _parts = new(rasm_rhino_display_pool.parts);
    private readonly Pool<rasm_rhino_cell> _cells = new(rasm_rhino_display_pool.cells);
    private readonly Pool<rasm_rhino_panel> _panels = new(rasm_rhino_display_pool.panels);
    private readonly Pool<rasm_rhino_key_edit> _keys = new(rasm_rhino_display_pool.keys);
    private readonly Pool<Guid> _objects = new(rasm_rhino_display_pool.objects);
    private readonly Pool<rasm_rhino_range> _texts = new(rasm_rhino_display_pool.texts);
    private readonly Pool<char> _characters = new(rasm_rhino_display_pool.characters);
    private readonly Pool<nint> _geometries = new(rasm_rhino_display_pool.geometries);
    private readonly Pool<rasm_rhino_font> _fonts = new(rasm_rhino_display_pool.fonts);

    public Pool<double> Values { get; } = new(rasm_rhino_display_pool.values);
    public Pool<rasm_rhino_scalar> Scalars { get; } = new(rasm_rhino_display_pool.scalars);
    public Pool<rasm_rhino_stop> Stops { get; } = new(rasm_rhino_display_pool.stops);

    private Pool[] Shapes
        => field ??= [_components, _operations, Scalars, _pieces, _formats, _graduations, Stops, _gradients, _styles, _fonts, _readoutRuns, _rails, _motions, _joins, _drags, _primitives, _parts, _cells, _panels, _keys, _objects, _texts, _characters];

    private Pool[] All => field ??= [.. Shapes.Append(Values).Append(_geometries).OrderBy(static pool => pool.Kind)];

    // --- [STATE]

    private readonly System.Collections.Generic.HashSet<GeometryBase> _retired = [with(ReferenceEqualityComparer.Instance)];
    private readonly Lowering _lowering = new();
    private rasm_rhino_display_list _header;

    public rasm_rhino_transition Transition { get; private set; }

    private sealed class Lowering {
        private static readonly EqualityComparer<(WidgetStyleSheet Sheet, WidgetRole Role, Option<uint> Series, bool Panel)> s_roles =
            EqualityComparer<(WidgetStyleSheet Sheet, WidgetRole Role, Option<uint> Series, bool Panel)>.Create(
                static (left, right) => ReferenceEquals(left.Sheet, right.Sheet) && (left.Role, left.Series, left.Panel) == (right.Role, right.Series, right.Panel),
                static key => HashCode.Combine(RuntimeHelpers.GetHashCode(key.Sheet), key.Role, key.Series, key.Panel));

        public List<Declaration> Declarations { get; } = [];
        public List<LaidPart> Parts { get; } = [];
        public Dictionary<Part, uint> Indices { get; } = [with(ReferenceEqualityComparer.Instance)];
        public List<LaidPanel> Panels { get; } = [];
        public Dictionary<(WidgetStyleSheet Sheet, WidgetRole Role, Option<uint> Series, bool Panel), uint> Roles { get; } = [with(s_roles)];
        public OrderedDictionary<(WidgetStyle Style, bool Panel), Unit> Requests { get; } = [];
        public Dictionary<Primitive.Built, GeometryBase> Built { get; } = [];
        public Dictionary<DisplayImage.Pixels, rasm_rhino_handle> Images { get; } = [];
        public OrderedDictionary<CommonObject, Crossing> Crossings { get; } = [with(ReferenceEqualityComparer.Instance)];
        public Dictionary<string, rasm_rhino_range> Strings { get; } = [with(StringComparer.Ordinal)];
        public Dictionary<(ValueFormat Format, int Digits), uint> Formats { get; } = [];
        public Dictionary<Rail, uint> Rails { get; } = [with(ReferenceEqualityComparer.Instance)];
        public Dictionary<(string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch), uint> Fonts { get; } = [];
        public List<Error> Faults { get; } = [];

        public void Clear() {
            Declarations.Clear();
            Parts.Clear();
            Indices.Clear();
            Panels.Clear();
            Roles.Clear();
            Requests.Clear();
            Built.Clear();
            Images.Clear();
            Crossings.Clear();
            Strings.Clear();
            Formats.Clear();
            Rails.Clear();
            Fonts.Clear();
            Faults.Clear();
        }
    }

    private sealed record Declaration(Measure Measure, uint First);

    private sealed record LaidPart(Part Part, bool Panel, uint Style, uint Readout, uint Label, uint Candidate);

    private sealed record LaidPanel(Panel Panel, uint Style, Seq<LaidRow> Rows);

    private sealed record LaidRow(PanelRow Row, uint Style, Seq<rasm_rhino_cell> Cells);

    private sealed record Crossing(CommonObject Held, nint Pointer, Option<uint> Crc, bool Owned) {
        public bool Keeps(Crossing prior) => ReferenceEquals(Held, prior.Held) && (Owned || (Crc.IsSome && Crc == prior.Crc));
    }

    // --- [LOWERING]

    public uint Declared(Measure measure) {
        uint first = _lowering.Declarations is [.., var last] ? last.First + (uint)last.Measure.Components.Count : 0u;
        _lowering.Declarations.Add(new Declaration(measure, first));
        return first;
    }

    public IO<Unit> Lowered(Widget widget, WidgetPresence presence, WidgetHost host, rasm_rhino_presence_flags stated)
        => from sourced in IO.lift(() => {
            Lay(widget, WidgetStyleSheet.Base.Combine(widget.StyleSheet), presence.StyleSheet, panel: false);
            return toSeq(_lowering.Parts.SelectMany(static laid => laid.Part.Primitives.Where(static primitive => primitive is Primitive.Built or Primitive.Image)).ToArray());
        })
           from built in toSeq(sourced.OfType<Primitive.Built>().Distinct())
               .TraverseM(held => held.Build.Bind(geometry => IO.lift(() => _lowering.Built[held] = geometry))).As()
           from acquired in toSeq(sourced.OfType<Primitive.Image>().Select(static image => image.Of).OfType<DisplayImage.Pixels>().Distinct())
               .TraverseM(pixels => resources.Images.Value.Find(pixels)
                   .Match(Some: static owned => IO.pure(owned.Value), None: () => Products.Replace(resources.Images, pixels, pixels.Acquire()))
                   .Bind(handle => IO.lift(() => _lowering.Images[pixels] = handle))).As()
           from environments in Styles.Environments(resources.Environment, toSeq(_lowering.Requests.Keys).Map(static request => request.Style))
           from written in IO.lift(() => Write(widget.Frame, presence, host, stated, environments.First, environments.Alternate))
           from verified in _lowering.Faults.Count is 0 ? IO.pure(written) : IO.fail<Unit>(Error.Many(toSeq(_lowering.Faults)))
           select verified;

    public IO<Unit> Trimmed
        => Products.Each(toSeq(resources.Images.Value.Keys).Filter(pixels => !_lowering.Images.ContainsKey(pixels)).Map(pixels => Products.Clear(resources.Images, pixels))).Map(static _ => unit);

    public T Settled<T>(Fin<T> outcome) where T : struct
        => outcome.IfFail(error => {
            _lowering.Faults.Add(error);
            return default;
        });

    public rasm_rhino_scalar Lowered(Scalar scalar) {
        uint first = (uint)_operations.Rows.Length;
        return scalar is Scalar.Constant(var constant)
            ? new() { constant = constant }
            : new() { program = new() { first = first, count = Emit(scalar) - first } };
    }

    public rasm_rhino_place Lowered(Place place) => new() { x = Lowered(place.X), y = Lowered(place.Y), z = Lowered(place.Z) };

    private static rasm_rhino_place At(Point3d at) => new() { x = new() { constant = at.X }, y = new() { constant = at.Y }, z = new() { constant = at.Z } };

    public rasm_rhino_range Lowered(string text)
        => text.Length is 0 ? default
        : _lowering.Strings.TryGetValue(text, out rasm_rhino_range held) ? held
        : _lowering.Strings[text] = _characters.Add(text.AsSpan());

    public uint Lowered((string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch) font)
        => _lowering.Fonts.TryGetValue(font, out uint at) ? at
        : _lowering.Fonts[font] = _fonts.Add(new rasm_rhino_font { family = Lowered(font.Family), weight = font.Weight, style = font.Slant, stretch = font.Stretch });

    public uint Lowered(GeometryBase geometry) => Crossed(geometry, owned: false);

    private rasm_rhino_range Lowered(Seq<Scalar> run) => Scalars.Add(run, Lowered);

    private rasm_rhino_range Lowered<T>(Seq<T> sources, Func<T, rasm_rhino_place> place)
        => Scalars.Each(sources, source => {
            rasm_rhino_place at = place(source);
            Scalars.Add(MemoryMarshal.Cast<rasm_rhino_place, rasm_rhino_scalar>(new ReadOnlySpan<rasm_rhino_place>(in at)));
        });

    private rasm_rhino_range Lowered(Seq<(Scalar From, Scalar To)> spans)
        => Scalars.Each(spans, span => {
            Scalars.Add(Lowered(span.From));
            Scalars.Add(Lowered(span.To));
        });

    private uint Emit(Scalar scalar)
        => 1u + scalar.Switch(
            this,
            constant: static (list, held) => list._operations.Add(new rasm_rhino_operation { kind = rasm_rhino_operation_kind.constant, constant = held.Value }),
            read: static (list, held) => list._operations.Add(new rasm_rhino_operation { kind = held.Kind, component = held.Of.First + (uint)held.At }),
            placed: static (list, held) => list._operations.Add(new rasm_rhino_operation { kind = rasm_rhino_operation_kind.placed, component = list.Index(held.Of), axis = (uint)held.Axis }),
            state: static (list, held) => list._operations.Add(new rasm_rhino_operation { kind = rasm_rhino_operation_kind.state, component = list.Index(held.Of) }),
            applied: static (list, held) => {
                list.Emit(held.Left);
                list.Emit(held.Right);
                return list._operations.Add(new rasm_rhino_operation { kind = held.Operation });
            },
            uniform: static (list, held) => list._operations.Add(new rasm_rhino_operation { kind = held.Kind, component = (uint)held.Modifier.AppKitMask }));

    private uint Index(Part part) => _lowering.Indices.TryGetValue(part, out uint at) ? at : Settled(Fin.Fail<uint>(Fault.Of(RhinoReason.Missing, typeof(Part))));

    // --- [LAYING]

    private static readonly Measure<double> s_side = Measure.Number(new NumberRange(0d, double.MaxValue), new ValueFormat.Number());
    private static readonly Measure<(double First, double Second)> s_cell = s_side.Zip(s_side);

    private void Lay(Widget widget, WidgetStyleSheet chain, WidgetStyleSheet over, bool panel) {
        WidgetStyleSheet sheet = chain.Combine(over);
        widget.Parts.AsEnumerable().ForEach(part => {
            uint at = (uint)_lowering.Parts.Count;
            uint style = ReferenceEquals(part.Style, WidgetStyle.Empty) ? Requested(sheet, part.Role, part.Series, panel) : Requested(sheet[part.Role, part.Series].Combine(part.Style), panel);
            _lowering.Indices.TryAdd(part, at);
            _lowering.Indices.TryAdd(part.Origin, at);
            _lowering.Parts.Add(new LaidPart(
                part,
                panel,
                style,
                part.Readout.IsSome ? Requested(sheet, WidgetRole.Readout, part.Series, panel) : style,
                part.Primitives.Exists(static primitive => primitive is Primitive.Ruler) ? Requested(sheet, WidgetRole.TickLabel, part.Series, panel) : style,
                part.Input is PartInput.Carry ? Requested(sheet, WidgetRole.Candidate, part.Series, panel) : style));
        });
        _keys.Add(toSeq(widget.Pressed.AsIterable()), pressed => Settled(Fault.Unless(pressed.Key.IsSupported, RhinoReason.Unsupported, pressed.Key)
            .Map(_ => new rasm_rhino_key_edit { key = pressed.Key.Character, modifiers = (uint)pressed.Key.Modifiers.AppKitMask, edit = pressed.Value.Index })));
        widget.Panels.AsEnumerable().ForEach(held => _lowering.Panels.Add(Lay(held, sheet, chain, over)));
    }

    private LaidPanel Lay(Panel panel, WidgetStyleSheet sheet, WidgetStyleSheet chain, WidgetStyleSheet over)
        => new(panel, Requested(sheet, panel.Role, None, panel: true), panel.Rows.Map(row => {
            uint style = Requested(sheet, row.Role, None, panel: true);
            return new LaidRow(
                row,
                style,
                new rasm_rhino_cell {
                    kind = rasm_rhino_cell_kind.row,
                    caption = row.Caption.Map(Lowered).IfNone(default(rasm_rhino_range)),
                    style = Requested(sheet, row.Fields.IsEmpty ? row.Role : WidgetRole.Caption, None, panel: true),
                }
                    .Cons(row.Fields.Map((field, column) => Lay(field, chain, over) with { column = (uint)column + 1u, style = style }).Strict()));
        }).Strict());

    private rasm_rhino_cell Lay(PanelField field, WidgetStyleSheet chain, WidgetStyleSheet over)
        => field.Switch(
            (List: this, Chain: chain, Over: over),
            drawn: static (state, held) => state.List.Lay(held, state.Chain, state.Over),
            entry: static (state, held) => new rasm_rhino_cell {
                kind = rasm_rhino_cell_kind.entry,
                text = state.List.Lowered(held.Text),
                placeholder = held.Placeholder.Map(state.List.Lowered).IfNone(default(rasm_rhino_range)),
                edit = held.Commit.Index,
            },
            list: static (_, held) => new rasm_rhino_cell { kind = rasm_rhino_cell_kind.list, component = held.Of.First });

    private rasm_rhino_cell Lay(PanelField.Drawn drawn, WidgetStyleSheet chain, WidgetStyleSheet over) {
        uint component = Declared(s_cell);
        Values.Reserve(s_cell.Components.Count);
        Property<(double First, double Second)> size = new(s_cell, component, "");
        Widget cell = drawn.Of(new CellSize(size[0], size[1]));
        uint first = (uint)_lowering.Parts.Count;
        Lay(cell, chain.Combine(cell.StyleSheet), over, panel: true);
        return new rasm_rhino_cell { kind = rasm_rhino_cell_kind.drawn, component = component, parts = new rasm_rhino_range { first = first, count = (uint)cell.Parts.Count } };
    }

    // --- [STYLES]

    private uint Requested(WidgetStyleSheet sheet, WidgetRole role, Option<uint> series, bool panel)
        => _lowering.Roles.TryGetValue((sheet, role, series, panel), out uint at) ? at : _lowering.Roles[(sheet, role, series, panel)] = Requested(sheet[role, series], panel);

    private uint Requested(WidgetStyle style, bool panel) {
        _ = _lowering.Requests.TryAdd((style, panel), unit, out int at);
        return (uint)at;
    }

    private rasm_rhino_style[] Resolved(StyleEnvironment environment)
        => [.. _lowering.Requests.Keys.Select(request => this.Style(request.Style, environment, Ground(environment, request.Panel)))];

    private static Unicolour Ground(StyleEnvironment environment, bool panel) => panel ? environment.Panel : environment.View;

    // --- [ROWS]

    private Unit Write(Option<Property<Plane>> frame, WidgetPresence presence, WidgetHost host, rasm_rhino_presence_flags stated, StyleEnvironment first, StyleEnvironment alternate) {
        _lowering.Declarations.ForEach((declaration, position) =>
            _components.Add(declaration.Measure.Components, component => Lowered(component, presence.Locked.Contains(position) ? rasm_rhino_component_flags.locked : default)));
        (rasm_rhino_style[] styles, rasm_rhino_style[] alternates) = (Resolved(first), Resolved(alternate));
        _styles.Add(styles);
        uint alternated = MemoryMarshal.AsBytes<rasm_rhino_style>(styles).SequenceEqual(MemoryMarshal.AsBytes<rasm_rhino_style>(alternates)) ? 0u : _styles.Add(alternates).first;
        _parts.Add(toSeq(_lowering.Parts), laid => Lowered(laid, Ground(first, laid.Panel), first));
        _lowering.Panels.ForEach(Lowered);
        (string singular, string plural) = host.Switch(
            overlay: static _ => ("", ""),
            objectHost: static held => (held.Singular, held.Plural),
            phantom: static held => (held.Singular, held.Plural),
            grips: static _ => ("", ""));
        _header = new rasm_rhino_display_list {
            scale = double.Max(presence.Scale, 0.25d),
            singular = Lowered(singular),
            plural = Lowered(plural),
            frame = frame.Map(static held => Run(held)).IfNone(default(rasm_rhino_range)),
            presence = stated | (presence.Visible ? default : rasm_rhino_presence_flags.hidden) | (presence.Enabled ? default : rasm_rhino_presence_flags.disabled) | (first.Dark ? rasm_rhino_presence_flags.dark : default),
            alternate = alternated,
        };
        Transition = Styles.Transition(WidgetStyleSheet.ValueTransition, first);
        _retired.ExceptWith(_lowering.Built.Values);
        _retired.ForEach(static geometry => geometry.Dispose());
        _retired.Clear();
        return unit;
    }

    private rasm_rhino_component Lowered(MeasureComponent component, rasm_rhino_component_flags locked)
        => new() {
            range = new Interval(component.Range.Low, component.Range.High),
            soft = component.Visible,
            increment = component.Range.Scale == NumberScale.Logarithmic
                ? component.Range.Stepped(component.Range.Low, 1d) / component.Range.Low
                : component.Range.Step.IfNone(() => component.Range.Stepped(component.Range.Low, 1d) - component.Range.Low),
            origin = component.Range.Origin.IfNone(component.Range.Low),
            rest = Indexed(component.Range.Rest, rest => Scalars.Add(new rasm_rhino_scalar { constant = rest })),
            format = Lowered(component.Format, component.Range.Decimals.IfNone(-1)),
            flags = (component.Range.Scale == NumberScale.Logarithmic ? rasm_rhino_component_flags.logarithmic : default)
                | (component.Adaptive ? rasm_rhino_component_flags.adaptive : default)
                | locked,
        };

    private uint Lowered(ValueFormat format, int digits)
        => _lowering.Formats.TryGetValue((format, digits), out uint at) ? at
        : _lowering.Formats[(format, digits)] = _formats.Add(format.Switch(
            (List: this, Row: new rasm_rhino_format { factor = 1d, dimension = 1, digits = digits }),
            length: static (state, held) => state.Row with { kind = rasm_rhino_format_kind.length, dimension = held.Dimension },
            angle: static (state, held) => state.Row with { kind = rasm_rhino_format_kind.angle, angle = held.Display },
            number: static (state, held) => state.Row with { kind = rasm_rhino_format_kind.number, factor = held.Factor, suffix = held.Suffix.Map(state.List.Lowered).IfNone(default(rasm_rhino_range)) },
            split: static (state, held) => state.Row with {
                kind = rasm_rhino_format_kind.split,
                pieces = state.List._pieces.Add(held.Pieces, piece => new rasm_rhino_piece { radix = piece.Radix, separator = state.List.Lowered(piece.Separator), padding = piece.Padding }),
            },
            item: static (state, held) => state.Row with { kind = rasm_rhino_format_kind.item, items = state.List._texts.Add(held.Labels, state.List.Lowered) }));

    private rasm_rhino_range Lowered(Readout readout)
        => _readoutRuns.Add(readout.Runs, run => run.Switch(
            this,
            text: static (list, held) => new rasm_rhino_readout_run { kind = rasm_rhino_readout_kind.text, text = list.Lowered(held.Content) },
            value: static (list, held) => new rasm_rhino_readout_run {
                kind = rasm_rhino_readout_kind.value,
                value = list.Lowered(held.Of),
                format = list.Lowered(held.Format, held.Of is Scalar.Read { Of: var property, At: var at } ? property.Measure.Components[at].Range.Decimals.IfNone(-1) : -1),
            },
            displacement: static (_, _) => new rasm_rhino_readout_run { kind = rasm_rhino_readout_kind.displacement }));

    // --- [PARTS]

    private rasm_rhino_part Lowered(LaidPart laid, Unicolour on, StyleEnvironment environment) {
        Part part = laid.Part;
        rasm_rhino_part framed = Framed(part.Frame);
        return framed with {
            frame_kind = laid.Panel ? rasm_rhino_frame_kind.screen : framed.frame_kind,
            shown = part.Shown.Map(Lowered).IfNone(s_whole),
            repeat = part.Repeat.Map(held => Lowered(held.Count)).IfNone(s_whole),
            repeat_offset = part.Repeat.Map(held => Lowered(held.Offset)).IfNone(default(rasm_rhino_place)),
            repeat_rotation = part.Repeat.Map(held => Lowered(held.Rotation)).IfNone(default(rasm_rhino_scalar)),
            input = Lowered(part.Input, laid.Candidate),
            primitives = _primitives.Add(part.Primitives, primitive => Lowered(primitive, laid.Label, on, environment)),
            motions = _motions.Add(part.Motions, Lowered),
            readout = part.Readout.Map(Lowered).IfNone(default(rasm_rhino_range)),
            tooltip = (part.Tooltip | Held(part.Input).Map(static held => held.Caption)).Map(Lowered).IfNone(default(rasm_rhino_range)),
            step = Indexed(part.Step | Held(part.Input), static held => held.First),
            secondary = Indexed(part.Secondary, static held => held.Index),
            group = Index(part.Group.IfNone(part)),
            style = laid.Style,
            readout_style = laid.Readout,
            flags = part.Enabled ? default : rasm_rhino_part_flags.disabled,
        };
    }

    private static readonly rasm_rhino_scalar s_whole = new() { constant = 1d };

    private rasm_rhino_part Framed(PartFrame frame)
        => frame.Switch(
            this,
            model: static (_, held) => new rasm_rhino_part { frame_kind = rasm_rhino_frame_kind.model, frame = held.Plane, origin = At(held.Plane.Origin) },
            sized: static (_, held) => new rasm_rhino_part { frame_kind = rasm_rhino_frame_kind.sized, frame = held.Plane, origin = At(held.Plane.Origin) },
            facing: static (list, held) => new rasm_rhino_part { frame_kind = rasm_rhino_frame_kind.facing, frame = Plane.WorldXY, origin = list.Lowered(held.Origin) },
            screen: static (list, held) => new rasm_rhino_part { frame_kind = rasm_rhino_frame_kind.screen, frame = Plane.WorldXY, projection = Indexed(held.Projection, list.Crossed) });

    private rasm_rhino_input Lowered(PartInput input, uint candidate)
        => input.Switch(
            (List: this, Candidate: candidate),
            passive: static (_, _) => new rasm_rhino_input { kind = rasm_rhino_input_kind.passive },
            press: static (_, held) => new rasm_rhino_input { kind = rasm_rhino_input_kind.press, edit = held.Run.Index },
            choose: static (_, held) => new rasm_rhino_input { kind = rasm_rhino_input_kind.choose, component = held.Of.First, choice = held.Value },
            hold: static (state, held) => new rasm_rhino_input { kind = rasm_rhino_input_kind.hold, drag = state.List._drags.Add(state.List.Lowered(held.Drag)) },
            enclose: static (state, held) => new rasm_rhino_input {
                kind = rasm_rhino_input_kind.enclose,
                joins = state.List._joins.Add(held.Members, static member => new rasm_rhino_join { when = s_whole, component = member.Flag.First }),
                places = state.List.Lowered(held.Members, member => state.List.Lowered(member.At)),
            },
            carry: static (state, held) => new rasm_rhino_input { kind = rasm_rhino_input_kind.carry, edit = held.Drop.Index, onto = held.Onto, candidate_style = state.Candidate });

    private static Option<Property> Held(PartInput input)
        => input.SwitchPartially<Option<Property>>(
            @default: static _ => None,
            choose: static held => Some(held.Of),
            hold: static held => held.Drag.Motions.Last.Map(static motion => motion.By));

    private static rasm_rhino_range Run(Property property) => new() { first = property.First, count = (uint)property.Measure.Components.Count };

    private static rasm_rhino_range Indexed<T>(Option<T> held, Func<T, uint> first) => held.Map(value => new rasm_rhino_range { first = first(value), count = 1u }).IfNone(default(rasm_rhino_range));

    // --- [MOTIONS]

    private rasm_rhino_motion Lowered(Motion motion) {
        rasm_rhino_motion moved = motion.Switch(
            this,
            translate: static (_, held) => Moved(rasm_rhino_motion_kind.translate, held.By, held.Plane, held.Axes),
            rotate: static (_, held) => Moved(rasm_rhino_motion_kind.rotate, held.By, held.Plane, held.Axes),
            scale: static (_, held) => Moved(rasm_rhino_motion_kind.scale, held.By, held.Plane, held.Axes),
            along: static (list, held) => new rasm_rhino_motion {
                kind = rasm_rhino_motion_kind.along,
                plane = Plane.WorldXY,
                components = Run(held.By),
                rail = list.Lowered(held.Rail),
                flags = held.FollowsTangent ? rasm_rhino_motion_flags.follows_tangent : default,
            });
        return moved with { origin = motion.Origin.Match(Some: Lowered, None: () => At(moved.plane.Origin)), spans = Lowered(motion.Spans) };
    }

    private static rasm_rhino_motion Moved(rasm_rhino_motion_kind kind, Property by, Plane plane, Axes axes)
        => new() { kind = kind, plane = plane, axes = axes.Mask, components = Run(by) };

    private uint Lowered(Rail rail)
        => _lowering.Rails.TryGetValue(rail, out uint at) ? at
        : _lowering.Rails[rail] = _rails.Add(rail.Shape.Match(
                Left: curve => new rasm_rhino_rail { geometry = Lowered(curve) },
                Right: path => new rasm_rhino_rail { places = Lowered(path.Through, Lowered), degree = path.Degree })
            with {
            from = Lowered(rail.From),
            to = Lowered(rail.To),
            flags = (rail.ByLength ? rasm_rhino_rail_flags.by_length : default) | (rail.Scale == NumberScale.Logarithmic ? rasm_rhino_rail_flags.logarithmic : default),
        });

    // --- [DRAGS]

    private rasm_rhino_drag Lowered(Drag drag)
        => new() {
            constraint = drag.Guide.LowerConstraint(Lowered),
            draw_bounds = drag.Guide.DrawBounds.IfNone(default(BoundingBox)),
            base_object = drag.Guide.BaseReference,
            @base = Lowered(drag.Base.ToSeq(), Lowered),
            distance = Indexed(drag.Distance, distance => Scalars.Add(new rasm_rhino_scalar { constant = distance })),
            motions = _motions.Add(drag.Motions, Lowered),
            limits = Lowered(drag.Limits),
            joins = _joins.Add(drag.Joins, join => new rasm_rhino_join { when = Lowered(join.When), component = join.Of.First }),
            snaps = Lowered(drag.Snaps),
            snap_points = Lowered(drag.SnapPoints, At),
            construction_points = Lowered(drag.ConstructionPoints, At),
            previews = _objects.Add(drag.Previews.AsSpan()),
            pressure = Indexed(drag.Pressure, static held => held.First),
            elevator = drag.Guide.Permits.Elevator,
            flags = drag.Guide.Flags,
            excluded = drag.Guide.ExcludedObject,
        };

    // --- [PRIMITIVES]

    private rasm_rhino_primitive Lowered(Primitive primitive, uint label, Unicolour on, StyleEnvironment environment)
        => primitive.Switch(
            (List: this, Label: label, On: on, StyleEnvironment: environment),
            geometry: static (state, held) => state.List.Lowered(held.Value, owned: false, state.List.Lowered(held.Fill, state.StyleEnvironment, state.On), held.Texture),
            built: static (state, held) => state.List.Lowered(state.List._lowering.Built[held], owned: true, default, None),
            sector: static (state, held) => new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.sector,
                fill = state.List.Lowered(held.Fill, state.StyleEnvironment, state.On),
                data = new() {
                    sector = new() {
                        plane = held.Plane,
                        origin = held.Origin.Match(Some: state.List.Lowered, None: () => At(held.Plane.Origin)),
                        inner = state.List.Lowered(held.Inner),
                        outer = state.List.Lowered(held.Outer),
                        from = state.List.Lowered(held.From),
                        to = state.List.Lowered(held.To),
                        start_arrow = held.Start,
                        end_arrow = held.End,
                    },
                },
            },
            path: static (state, held) => held.Through is [var at]
                ? Point(state.List.Lowered(at))
                : new rasm_rhino_primitive {
                    kind = rasm_rhino_primitive_kind.path,
                    fill = state.List.Lowered(held.Fill, state.StyleEnvironment, state.On),
                    data = new() {
                        path = new() {
                            places = state.List.Lowered(held.Through, state.List.Lowered),
                            degree = held.Degree,
                            start_arrow = held.Start,
                            end_arrow = held.End,
                            flags = (held.Interpolated ? rasm_rhino_path_flags.interpolated : default) | (held.Closed ? rasm_rhino_path_flags.closed : default),
                        },
                    },
                },
            samples: static (state, held) => new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.path,
                data = new() {
                    path = new() {
                        samples = state.List.Scalars.Add(held.Values, static value => new rasm_rhino_scalar { constant = value }),
                        spans = state.List.Lowered(Seq(held.Across, held.Along)),
                        degree = 1,
                    },
                },
            },
            ruler: static (state, held) => new rasm_rhino_primitive { kind = rasm_rhino_primitive_kind.ruler, data = new() { ruler = state.List.Lowered(held, state.Label) } },
            shape: static (_, held) => new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.shape,
                data = new() {
                    shape = held.Form.Lowered with {
                        unit = held.Unit,
                        sweep = held.Sweep.Map(static sweep => new rasm_rhino_sweep {
                            horizontal = sweep.Horizontal,
                            vertical = sweep.Vertical,
                            latitudes = sweep.Latitudes,
                            longitudes = sweep.Longitudes,
                            latitude_highlight = sweep.LatitudeHighlight.IfNone(0),
                            longitude_highlight = sweep.LongitudeHighlight.IfNone(0),
                        }).IfNone(default(rasm_rhino_sweep)),
                    },
                },
            },
            label: static (state, held) => new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.label,
                data = new() {
                    label = new() {
                        at = state.List.Lowered(held.At),
                        readout = state.List.Lowered(held.Readout),
                        along = state.List.Lowered(held.Along.ToSeq(), static along => At((Point3d)along)),
                        offset = held.Offset,
                        priority = held.Priority,
                        horizontal = held.Horizontal,
                        vertical = held.Vertical,
                    },
                },
            },
            image: static (state, held) => new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.image,
                data = new() {
                    image = held.Of.Switch(
                            state.List,
                            svg: static (list, svg) => new rasm_rhino_image { svg = list.Lowered(svg.Text) },
                            pixels: static (list, pixels) => new rasm_rhino_image { image = list._lowering.Images[pixels] })
                        with { at = state.List.Lowered(held.At), width = state.List.Lowered(held.Width), height = state.List.Lowered(held.Height) },
                },
            },
            @object: static (_, held) => new rasm_rhino_primitive { kind = rasm_rhino_primitive_kind.@object, data = new() { @object = held.Id } });

    private rasm_rhino_primitive Lowered(GeometryBase geometry, bool owned, rasm_rhino_range fill, Option<string> texture)
        => geometry is Point point
            ? Point(At(point.Location))
            : new rasm_rhino_primitive {
                kind = rasm_rhino_primitive_kind.geometry,
                fill = fill,
                data = new() { geometry = new() { geometry = Crossed(geometry, owned), texture = texture.Map(Lowered).IfNone(default(rasm_rhino_range)) } },
            };

    private static rasm_rhino_primitive Point(rasm_rhino_place at) => new() { kind = rasm_rhino_primitive_kind.point, data = new() { point = at } };

    private rasm_rhino_range Lowered(Option<Gradient> fill, StyleEnvironment environment, Unicolour on)
        => Indexed(fill, gradient => _gradients.Add(this.Fill(gradient, environment, on)));

    private rasm_rhino_graduation Lowered(Graduation graduation)
        => new() { step = graduation.Step, marks = Lowered(graduation.Marks), divisions = (uint)graduation.Divisions, format = Lowered(graduation.Format, -1) };

    private rasm_rhino_ruler Lowered(Primitive.Ruler ruler, uint label) {
        (Scalar from, Scalar to) = ruler.Drawn.IfNone((ruler.Rail.From, ruler.Rail.To));
        (Plane plane, rasm_rhino_ruler_flags faces) = ruler.Facing.Switch(
            view: static _ => (Plane.WorldXY, default(rasm_rhino_ruler_flags)),
            normal: static _ => (Plane.WorldXY, rasm_rhino_ruler_flags.faces_normal),
            @in: static held => (held.Plane, rasm_rhino_ruler_flags.faces_plane));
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
                | (ruler.Labeled ? rasm_rhino_ruler_flags.labels : default)
                | (ruler.AlignedLabels ? rasm_rhino_ruler_flags.aligned_labels : default)
                | (ruler.Snaps ? rasm_rhino_ruler_flags.snaps : default),
        };
    }

    // --- [PANELS]

    private void Lowered(LaidPanel laid) {
        PanelPlacement placement = laid.Panel.Placement;
        uint at = _panels.Add(new rasm_rhino_panel {
            tracked = Lowered(placement.Tracked.ToSeq(), Lowered),
            dismissed = Indexed(placement.Dismissed, static edit => edit.Index),
            style = laid.Style,
            width = laid.Panel.Width,
            inset = placement.Inset,
            horizontal = placement.Horizontal,
            vertical = placement.Vertical,
            flags = (placement.FillsWidth ? rasm_rhino_panel_flags.fills_width : default) | (placement.AtPointer ? rasm_rhino_panel_flags.at_pointer : default),
        });
        laid.Rows.ForEach((row, index) => {
            rasm_rhino_scalar shown = row.Row.Shown.Map(Lowered).IfNone(s_whole);
            rasm_rhino_scalar extent = _styles.Rows[(int)row.Style].states[(int)rasm_rhino_style_state.idle].extent;
            _cells.Add(row.Cells, cell => cell with { shown = shown, extent = extent, panel = at, row = (uint)index });
        });
    }

    // --- [GEOMETRY]

    private uint Crossed(GeometryBase geometry, bool owned)
        => Crossed(geometry, held => new Crossing(held, Interop.NativeGeometryConstPointer(geometry), owned ? None : Digest(geometry), owned));

    private uint Crossed(ViewportInfo viewport) => Crossed(viewport, held => new Crossing(held, Interop.NativeNonConstPointer(viewport), None, Owned: false));

    private uint Crossed(CommonObject held, Func<CommonObject, Crossing> crossing) {
        int at = _lowering.Crossings.IndexOf(held);
        _ = at >= 0 || _lowering.Crossings.TryAdd(held, crossing(held));
        return (uint)(at >= 0 ? at : _lowering.Crossings.Count - 1);
    }

    private static Option<uint> Digest(GeometryBase geometry)
        => geometry.DataCRC(0u) switch {
            var crc when crc is not 0u || geometry.DataCRC(1u) is not 1u => Some(crc),
            _ => None,
        };

    // --- [CROSSING]

    public bool Shaped(DisplayList other)
        => Pool.Equal(in _header, in other._header)
        && _lowering.Crossings.Count == other._lowering.Crossings.Count
        && _lowering.Crossings.Values.Zip(other._lowering.Crossings.Values).All(static pair => pair.First.Keeps(pair.Second))
        && Shapes.Zip(other.Shapes).All(static pair => pair.First.Same(pair.Second));

    public rasm_rhino_status Add(rasm_rhino_session* session, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* list) {
        rasm_rhino_display_list rows = Headed([]);
        rasm_rhino_status status = NativeMethods.rasm_rhino_display_list_add(session, &rows, callbacks, list);
        GC.KeepAlive(this);
        return status;
    }

    public rasm_rhino_status Define(rasm_rhino_session* session, rasm_rhino_handle list, DisplayList prior, Option<int> animate)
        => Shaped(prior)
            ? (Values.Same(prior.Values) ? Some(0) : animate).Match(
                Some: width => SetValues(session, list, Values.Rows[..width], width is 0 ? default : Transition),
                None: () => Define(session, list, prior))
            : Define(session, list, prior);

    private rasm_rhino_status Define(rasm_rhino_session* session, rasm_rhino_handle list, DisplayList prior) {
        rasm_rhino_display_list rows = Headed(prior._lowering.Crossings.Values);
        rasm_rhino_status status = NativeMethods.rasm_rhino_display_list_define(session, list, &rows);
        GC.KeepAlive(this);
        return status;
    }

    private rasm_rhino_display_list Headed(IList<Crossing> kept) {
        _geometries.Rewritten([.. _lowering.Crossings.Values.Select((crossing, at) => at < kept.Count && crossing.Keeps(kept[at]) ? 0 : crossing.Pointer)]);
        rasm_rhino_display_list rows = _header;
        System.Array.ConvertAll(All, static pool => pool.Native).CopyTo(rows.pools);
        return rows;
    }

    public static rasm_rhino_status SetValues(rasm_rhino_session* session, rasm_rhino_handle list, ReadOnlySpan<double> values, rasm_rhino_transition transition) {
        fixed (double* data = values)
            return NativeMethods.rasm_rhino_display_list_values_set(session, list, 0u, data, (nuint)values.Length, transition);
    }

    // --- [LIFECYCLE]

    public DisplayList Cleared() {
        _retired.UnionWith(_lowering.Built.Values);
        _lowering.Clear();
        System.Array.ForEach(All, static pool => pool.Clear());
        _header = default;
        Transition = default;
        return this;
    }

    public void Dispose() {
        _retired.UnionWith(_lowering.Built.Values);
        _retired.ForEach(static geometry => geometry.Dispose());
    }
}
