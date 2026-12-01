using System.Buffers;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Rhino.Display;
using Rasm.Rhino.UI.Numeric;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.Rhino.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Pool : IDisposable {
    public abstract void Clear();

    public abstract bool Same(Pool other);

    public abstract void Dispose();

    public static bool Equal<T>(in T left, in T right) where T : unmanaged =>
        MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in left)).SequenceEqual(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in right)));
}

internal sealed class Pool<T> : Pool where T : unmanaged {

    // --- [ROWS]

    private readonly ArrayPoolBufferWriter<T> rows = new();

    public ReadOnlySpan<T> Rows => rows.WrittenSpan;

    public uint Add(T row) {
        Reserve(1)[0] = row;
        return (uint)rows.WrittenCount - 1u;
    }

    public RasmRhinoRange Add(ReadOnlySpan<T> added) {
        RasmRhinoRange range = new() { first = (uint)rows.WrittenCount, count = (uint)added.Length };
        rows.Write(added);
        return range;
    }

    public RasmRhinoRange Add<TSource>(Seq<TSource> sources, Func<TSource, T> row) {
        using SpanOwner<T> lowered = SpanOwner<T>.Allocate(sources.Count, AllocationMode.Clear);
        int at = 0;
        foreach (TSource source in sources)
            lowered.Span[at++] = row(source);
        return Add(lowered.Span);
    }

    public uint Interned(T row) {
        for (int at = 0; at < rows.WrittenCount; at++)
            if (Equal(in Rows[at], in row))
                return (uint)at;
        return Add(row);
    }

    public Span<T> Reserve(int count) {
        Span<T> reserved = rows.GetSpan(count)[..count];
        reserved.Clear();
        rows.Advance(count);
        return reserved;
    }

    // --- [LIFECYCLE]

    public override void Clear() => rows.Clear();

    public override bool Same(Pool other) => other is Pool<T> held && MemoryMarshal.AsBytes(Rows).SequenceEqual(MemoryMarshal.AsBytes(held.Rows));

    public override void Dispose() => rows.Dispose();
}

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class DisplayPools(AtomHashMap<DisplayImage.Pixels, RasmRhinoHandle> images) : IDisposable {

    // --- [POOLS]

    private readonly Pool<RasmRhinoComponent> components = new();

    public Pool<double> Values { get; } = new();

    private readonly Pool<RasmRhinoOperation> operations = new();

    public Pool<RasmRhinoScalar> Scalars { get; } = new();

    private readonly Pool<RasmRhinoPiece> pieces = new();

    private readonly Pool<RasmRhinoFormat> formats = new();

    private readonly Pool<RasmRhinoGraduation> graduations = new();

    public Pool<RasmRhinoStop> Stops { get; } = new();

    private readonly Pool<RasmRhinoGradient> gradients = new();

    private readonly Pool<RasmRhinoStyle> styles = new();

    public Pool<RasmRhinoFont> Fonts { get; } = new();

    private readonly Pool<RasmRhinoReadingRun> readings = new();

    private readonly Pool<RasmRhinoRail> rails = new();

    private readonly Pool<RasmRhinoMotion> motions = new();

    private readonly Pool<RasmRhinoJoin> joins = new();

    private readonly Pool<RasmRhinoDrag> drags = new();

    private readonly Pool<RasmRhinoPrimitive> primitives = new();

    private readonly Pool<RasmRhinoPart> parts = new();

    private readonly Pool<RasmRhinoCell> cells = new();

    private readonly Pool<RasmRhinoPanel> panels = new();

    private readonly Pool<RasmRhinoKeyEdit> keys = new();

    private readonly Pool<Guid> objects = new();

    private readonly Pool<RasmRhinoRange> texts = new();

    private readonly Pool<char> characters = new();

    private Pool[] Shapes =>
        field ??= new Pool[] { components, operations, Scalars, pieces, formats, graduations, Stops, gradients, styles, Fonts, readings, rails, motions, joins, drags, primitives, parts, cells, panels, keys, objects, texts, characters };

    private Pool[] All => field ??= [Values, .. Shapes];

    // --- [STATE]

    private readonly List<CommonObject> retired = [];
    private Lowering lowering = new();
    private RasmRhinoDisplayList header;

    public RasmRhinoTransition Transition { get; private set; }

    private sealed class Lowering {
        public List<Declaration> Declarations { get; } = [];
        public List<LaidPart> Parts { get; } = [];
        public Dictionary<Part, uint> Indices { get; } = new(ReferenceEqualityComparer.Instance);
        public List<LaidPanel> Panels { get; } = [];
        public OrderedDictionary<(WidgetStyle Style, bool Panel), Unit> Requests { get; } = new();
        public Dictionary<Primitive.Built, GeometryBase> Built { get; } = new();
        public OrderedDictionary<CommonObject, Crossing> Crossings { get; } = new(ReferenceEqualityComparer.Instance);
        public Dictionary<string, RasmRhinoRange> Strings { get; } = new(StringComparer.Ordinal);
        public Dictionary<(ValueFormat Format, int Digits), uint> Formats { get; } = new();
        public Dictionary<Rail, uint> Rails { get; } = new(ReferenceEqualityComparer.Instance);
        public List<Error> Faults { get; } = [];
    }

    private sealed record Declaration(Measure Measure, uint First);

    private sealed record LaidPart(Part Part, bool Panel, uint Style, uint Readout, uint Label, uint Candidate);

    private sealed record LaidPanel(Panel Panel, uint Style, Seq<LaidRow> Rows);

    private sealed record LaidRow(PanelRow Row, uint Style, Seq<RasmRhinoCell> Cells);

    private sealed record Crossing(CommonObject Held, nint Pointer, Option<uint> Crc, bool Owned) {
        public bool Keeps(Crossing prior) => ReferenceEquals(Held, prior.Held) && (Owned || (Crc.IsSome && Crc == prior.Crc));
    }

    // --- [LOWERING]

    public uint Declared(Measure measure) {
        uint first = lowering.Declarations is [.., var last] ? last.First + (uint)last.Measure.Components.Count : 0u;
        lowering.Declarations.Add(new Declaration(measure, first));
        return first;
    }

    public IO<Unit> Lowered(Widget widget, WidgetPresence presence, WidgetHost host, RasmRhinoPresenceFlagBits stated, double refresh) =>
        from expanded in IO.lift(() => Lay(widget, WidgetStyleSheet.Base.Combine(widget.StyleSheet), presence.StyleSheet, panel: false))
        from built in toSeq(lowering.Parts.SelectMany(static laid => laid.Part.Primitives).OfType<Primitive.Built>().Distinct())
            .TraverseM(held => held.Build.Bind(geometry => IO.lift(() => lowering.Built[held] = geometry))).As()
        from acquired in toSeq(lowering.Parts.SelectMany(static laid => laid.Part.Primitives).OfType<Primitive.Image>().Select(static image => image.Of).OfType<DisplayImage.Pixels>().Distinct())
            .TraverseM(pixels => images.Find(pixels).Match(Some: static handle => IO.pure(handle), None: () => pixels.Acquire().Map(handle => images.FindOrAdd(pixels, handle)))).As()
        from environments in Styles.Environments(toSeq(lowering.Requests.Keys).Map(static request => request.Style))
        from tables in IO.lift(Resolve(environments))
        from written in IO.lift(() => Write(widget.Frame, presence, host, stated, refresh, environments.First, tables))
        from verified in lowering.Faults.Count is 0 ? IO.pure(written) : IO.fail<Unit>(Error.Many(toSeq(lowering.Faults)))
        select verified;

    public RasmRhinoScalar Lowered(Scalar scalar) {
        if (scalar is Scalar.Constant constant)
            return new RasmRhinoScalar { constant = constant.Value };
        uint first = (uint)operations.Rows.Length;
        Emit(scalar);
        return new RasmRhinoScalar { program = new RasmRhinoRange { first = first, count = (uint)operations.Rows.Length - first } };
    }

    public RasmRhinoPlace Lowered(Place place) => new() { x = Lowered(place.X), y = Lowered(place.Y), z = Lowered(place.Z) };

    public RasmRhinoRange Lowered(string text) =>
        text.Length is 0 ? default
        : lowering.Strings.TryGetValue(text, out RasmRhinoRange held) ? held
        : lowering.Strings[text] = characters.Add(text.AsSpan());

    public uint Lowered(GeometryBase geometry) => Crossed(geometry, owned: false);

    private RasmRhinoRange Lowered(Seq<Scalar> run) => Scalars.Add(run, Lowered);

    private RasmRhinoRange Lowered(Seq<Place> places) => Lowered(places.Bind(static place => Seq(place.X, place.Y, place.Z)));

    private void Emit(Scalar scalar) =>
        scalar.Switch(
            this,
            constant: static (pools, held) => pools.operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.Constant, constant = held.Value }),
            read: static (pools, held) => pools.operations.Add(new RasmRhinoOperation { kind = held.Kind, component = held.Of.First + (uint)held.At }),
            placed: static (pools, held) => pools.operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.Placed, component = pools.Index(held.Of), axis = (uint)held.Axis }),
            state: static (pools, held) => pools.operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.State, component = pools.Index(held.Of) }),
            applied: static (pools, held) => {
                pools.Emit(held.Left);
                pools.Emit(held.Right);
                pools.operations.Add(new RasmRhinoOperation { kind = held.Operation });
            },
            uniform: static (pools, held) => pools.operations.Add(new RasmRhinoOperation { kind = held.Kind, component = Masked(held.Modifier) }));

    private uint Index(Part part) {
        if (lowering.Indices.TryGetValue(part, out uint at))
            return at;
        lowering.Faults.Add(Fault.Of(RhinoReason.Missing, part));
        return 0u;
    }

    private static readonly Seq<(ModifierKey Modifier, uint Mask)> Modifiers = [
        (ModifierKey.MacCommand, (uint)NSEventModifierMask.CommandKeyMask),
        (ModifierKey.Shift, (uint)NSEventModifierMask.ShiftKeyMask),
        (ModifierKey.Alt, (uint)NSEventModifierMask.AlternateKeyMask),
        (ModifierKey.MacControl, (uint)NSEventModifierMask.ControlKeyMask),
    ];

    private static uint Masked(ModifierKey modifier) => Modifiers.Fold(0u, (mask, row) => modifier.HasFlag(row.Modifier) ? mask | row.Mask : mask);

    // --- [LAYING]

    private static readonly Measure<(double First, double Second)> Cell =
        Measures.Number(new NumberRange(0d, double.MaxValue), new ValueFormat.Number()) switch {
            var side => side.Zip(side),
        };

    private void Lay(Widget widget, WidgetStyleSheet chain, WidgetStyleSheet over, bool panel) {
        WidgetStyleSheet sheet = chain.Combine(over);
        foreach (Part part in widget.Parts) {
            lowering.Indices.TryAdd(part, (uint)lowering.Parts.Count);
            uint style = Requested(sheet[part.Role, part.Series].Combine(part.Style), panel);
            lowering.Parts.Add(new LaidPart(
                part,
                panel,
                style,
                part.Readout.IsSome ? Requested(sheet[WidgetRole.Readout, part.Series], panel) : style,
                part.Primitives.Exists(static primitive => primitive is Primitive.Ruler) ? Requested(sheet[WidgetRole.TickLabel, part.Series], panel) : style,
                part.Input is PartInput.Carry ? Requested(sheet[WidgetRole.Candidate, part.Series], panel) : style));
        }
        foreach (((KeyboardKey key, ModifierKey modifier), StateEdit edit) in widget.Pressed)
            keys.Add(new RasmRhinoKeyEdit { key = (uint)key, modifiers = Masked(modifier), edit = edit.Index });
        foreach (Panel held in widget.Panels)
            lowering.Panels.Add(Lay(held, sheet, chain, over));
    }

    private LaidPanel Lay(Panel panel, WidgetStyleSheet sheet, WidgetStyleSheet chain, WidgetStyleSheet over) =>
        new(panel, Requested(sheet[panel.Role, None], panel: true), panel.Rows.Map(row => Requested(sheet[row.Role, None], panel: true) switch {
            var style => new LaidRow(
                row,
                style,
                new RasmRhinoCell {
                    kind = RasmRhinoCellKind.Row,
                    caption = row.Caption.Map(Lowered).IfNone(default(RasmRhinoRange)),
                    style = Requested(sheet[row.Fields.IsEmpty ? row.Role : WidgetRole.Caption, None], panel: true),
                }
                    .Cons(row.Fields.Map((field, column) => Lay(field, chain, over) with { column = (uint)column + 1u, style = style }).Strict())),
        }).Strict());

    private RasmRhinoCell Lay(PanelField field, WidgetStyleSheet chain, WidgetStyleSheet over) =>
        field.Switch(
            (Pools: this, Chain: chain, Over: over),
            drawn: static (state, held) => state.Pools.Lay(held, state.Chain, state.Over),
            entry: static (state, held) => new RasmRhinoCell {
                kind = RasmRhinoCellKind.Entry,
                text = state.Pools.Lowered(held.Text),
                placeholder = held.Placeholder.Map(state.Pools.Lowered).IfNone(default(RasmRhinoRange)),
                edit = held.Commit.Index,
            },
            list: static (_, held) => new RasmRhinoCell { kind = RasmRhinoCellKind.List, component = held.Of.First });

    private RasmRhinoCell Lay(PanelField.Drawn drawn, WidgetStyleSheet chain, WidgetStyleSheet over) {
        uint component = Declared(Cell);
        _ = Values.Reserve(Cell.Components.Count);
        Parameter<(double First, double Second)> size = new(Cell, component, "");
        Widget cell = drawn.Of(new CellSize(size[0], size[1]));
        uint first = (uint)lowering.Parts.Count;
        Lay(cell, chain.Combine(cell.StyleSheet), over, panel: true);
        return new RasmRhinoCell { kind = RasmRhinoCellKind.Drawn, component = component, parts = new RasmRhinoRange { first = first, count = (uint)cell.Parts.Count } };
    }

    // --- [STYLES]

    private uint Requested(WidgetStyle style, bool panel) {
        _ = lowering.Requests.TryAdd((style, panel), unit, out int at);
        return (uint)at;
    }

    private Fin<Seq<(RasmRhinoStyle First, RasmRhinoStyle Alternate)>> Resolve((StyleEnvironment First, StyleEnvironment Alternate) environments) =>
        toSeq(lowering.Requests.Keys).TraverseM(request =>
            from first in this.Style(request.Style, environments.First, Ground(environments.First, request.Panel))
            from alternate in this.Style(request.Style, environments.Alternate, Ground(environments.Alternate, request.Panel))
            select (First: first, Alternate: alternate)).As();

    private static Unicolour Ground(StyleEnvironment environment, bool panel) => panel ? environment.Panel : environment.View;

    // --- [ROWS]

    private Unit Write(
        Option<Parameter<Plane>> frame, WidgetPresence presence, WidgetHost host, RasmRhinoPresenceFlagBits stated, double refresh, StyleEnvironment first, Seq<(RasmRhinoStyle First, RasmRhinoStyle Alternate)> tables) {
        for (int position = 0; position < lowering.Declarations.Count; position++) {
            bool locked = presence.Locked.Exists(held => held == position);
            components.Add(lowering.Declarations[position].Measure.Components, component => Lowered(component, locked));
        }
        bool alternates = tables.Exists(static pair => !Pool.Equal(in pair.First, in pair.Alternate));
        styles.Add(tables, static pair => pair.First);
        if (alternates)
            styles.Add(tables, static pair => pair.Alternate);
        foreach (LaidPart laid in lowering.Parts)
            parts.Add(Lowered(laid, Ground(first, laid.Panel), first));
        foreach (LaidPanel laid in lowering.Panels)
            Lowered(laid);
        (string singular, string plural) = host.Switch(
            overlay: static _ => ("", ""),
            resident: static held => (held.Singular, held.Plural),
            phantom: static held => (held.Singular, held.Plural));
        header = new RasmRhinoDisplayList {
            refresh = refresh,
            scale = double.Max(presence.Scale, 0.25d),
            singular = Lowered(singular),
            plural = Lowered(plural),
            frame = frame.Map(static held => Run(held)).IfNone(default(RasmRhinoRange)),
            presence = stated | (presence.Visible ? default : RasmRhinoPresenceFlagBits.Hidden) | (presence.Enabled ? default : RasmRhinoPresenceFlagBits.Disabled) | (first.Dark ? RasmRhinoPresenceFlagBits.Dark : default),
            alternate = alternates ? (uint)tables.Count : 0u,
        };
        Transition = Styles.Transition(WidgetStyleSheet.ValueTransition, first);
        foreach (CommonObject held in retired.Where(held => !lowering.Crossings.ContainsKey(held)))
            held.Dispose();
        retired.Clear();
        return unit;
    }

    private RasmRhinoComponent Lowered(MeasureComponent component, bool locked) =>
        new() {
            range = new Interval(component.Range.Low, component.Range.High),
            soft = component.Visible,
            increment = component.Range.Step.IfNone(() => component.Range.Stepped(component.Range.Low, 1d) - component.Range.Low),
            origin = component.Range.Origin.IfNone(component.Range.Low),
            rest = Lowered(component.Range.Rest.Map(static rest => (Scalar)rest).ToSeq()),
            format = Lowered(component.Format, component.Range.Decimals.IfNone(-1)),
            flags = (component.Range.Scale == NumberScale.Logarithmic ? RasmRhinoComponentFlagBits.Logarithmic : default)
                | (component.Adaptive ? RasmRhinoComponentFlagBits.Adaptive : default)
                | (locked ? RasmRhinoComponentFlagBits.Locked : default),
        };

    private uint Lowered(ValueFormat format, int digits) =>
        lowering.Formats.TryGetValue((format, digits), out uint at) ? at
        : lowering.Formats[(format, digits)] = formats.Add(format.Switch(
            (Pools: this, Row: new RasmRhinoFormat { factor = 1d, dimension = 1, digits = digits }),
            length: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Length, dimension = held.Dimension },
            angle: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Angle, angle = held.Display },
            number: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Number, factor = held.Factor, suffix = held.Suffix.Map(state.Pools.Lowered).IfNone(default(RasmRhinoRange)) },
            split: static (state, held) => state.Row with {
                kind = RasmRhinoFormatKind.Split,
                pieces = state.Pools.pieces.Add(held.Pieces, piece => new RasmRhinoPiece { radix = piece.Radix, separator = state.Pools.Lowered(piece.Separator), padding = piece.Padding }),
            },
            item: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Item, items = state.Pools.texts.Add(held.Labels, state.Pools.Lowered) }));

    private RasmRhinoRange Lowered(Reading reading) =>
        readings.Add(reading.Runs, run => run.Switch(
            this,
            text: static (pools, held) => new RasmRhinoReadingRun { kind = RasmRhinoReadingKind.Text, text = pools.Lowered(held.Content) },
            value: static (pools, held) => new RasmRhinoReadingRun {
                kind = RasmRhinoReadingKind.Value,
                value = pools.Lowered(held.Of),
                format = pools.Lowered(held.Format, held.Of is Scalar.Read { Of: var parameter, At: var at } ? parameter.Measure.Components[at].Range.Decimals.IfNone(-1) : -1),
            },
            displacement: static (_, _) => new RasmRhinoReadingRun { kind = RasmRhinoReadingKind.Displacement }));

    // --- [PARTS]

    private RasmRhinoPart Lowered(LaidPart laid, Unicolour on, StyleEnvironment environment) =>
        laid.Part switch {
            var part => Framed(part.Frame, laid.Panel) with {
                shown = Lowered(part.Shown.IfNone(1d)),
                repeat = Lowered(part.Repeat.Map(static held => held.Count).IfNone(1d)),
                repeat_offset = Lowered(part.Repeat.Map(static held => held.Offset).IfNone(Point3d.Origin)),
                repeat_turn = Lowered(part.Repeat.Map(static held => held.Turn).IfNone(0d)),
                input = Lowered(part.Input, laid.Candidate),
                primitives = primitives.Add(part.Primitives, primitive => Lowered(primitive, laid.Label, on, environment)),
                motions = motions.Add(part.Motions, Lowered),
                readout = part.Readout.Map(Lowered).IfNone(default(RasmRhinoRange)),
                tooltip = (part.Tooltip | Held(part.Input).Map(static held => held.Caption)).Map(Lowered).IfNone(default(RasmRhinoRange)),
                step = Indexed(part.Step || Held(part.Input), static held => held.First),
                secondary = Indexed(part.Secondary, static held => held.Index),
                group = part.Group.Match(Some: Index, None: () => Index(part)),
                style = laid.Style,
                readout_style = laid.Readout,
                flags = part.Enabled ? default : RasmRhinoPartFlagBits.Disabled,
            },
        };

    private RasmRhinoPart Framed(PartFrame frame, bool celled) =>
        frame.Switch(
            this,
            model: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Model, frame = held.Plane, origin = pools.Lowered((Place)held.Plane.Origin) },
            sized: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Sized, frame = held.Plane, origin = pools.Lowered((Place)held.Plane.Origin) },
            facing: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Facing, frame = Plane.WorldXY, origin = pools.Lowered(held.Origin) },
            screen: static (pools, held) => new RasmRhinoPart {
                frame_kind = RasmRhinoFrameKind.Screen,
                frame = Plane.WorldXY,
                origin = pools.Lowered((Place)Point3d.Origin),
                projection = Indexed(held.Projection, pools.Crossed),
            }) switch {
                var row => celled ? row with { frame_kind = RasmRhinoFrameKind.Screen } : row,
            };

    private RasmRhinoInput Lowered(PartInput input, uint candidate) =>
        input.Switch(
            (Pools: this, Candidate: candidate),
            passive: static (_, _) => new RasmRhinoInput { kind = RasmRhinoInputKind.Passive },
            press: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Press, edit = held.Run.Index },
            choose: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Choose, component = held.Of.First, choice = held.Value },
            hold: static (state, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Hold, drag = state.Pools.drags.Add(state.Pools.Lowered(held.Drag)) },
            enclose: static (state, held) => new RasmRhinoInput {
                kind = RasmRhinoInputKind.Enclose,
                joins = state.Pools.joins.Add(held.Members, static member => new RasmRhinoJoin { when = new RasmRhinoScalar { constant = 1d }, component = member.Flag.First }),
                places = state.Pools.Lowered(held.Members.Map(static member => member.At)),
            },
            carry: static (state, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Carry, edit = held.Drop.Index, onto = held.Onto, candidate_style = state.Candidate });

    private static Option<Parameter> Held(PartInput input) =>
        input.Switch<Option<Parameter>>(
            passive: static _ => None,
            press: static _ => None,
            choose: static held => Some(held.Of),
            hold: static held => held.Drag.Motions.Last.Map(static motion => motion.By),
            enclose: static _ => None,
            carry: static _ => None);

    private static RasmRhinoRange Run(Parameter parameter) => new() { first = parameter.First, count = (uint)parameter.Measure.Components.Count };

    private static RasmRhinoRange Indexed<T>(Option<T> held, Func<T, uint> first) => held.Map(value => new RasmRhinoRange { first = first(value), count = 1u }).IfNone(default(RasmRhinoRange));

    // --- [MOTIONS]

    private RasmRhinoMotion Lowered(Motion motion) =>
        motion.Switch(
            this,
            translate: static (_, held) => Moved(RasmRhinoMotionKind.Translate, held.By, held.Plane, held.Axes),
            turn: static (_, held) => Moved(RasmRhinoMotionKind.Turn, held.By, held.Plane, held.Axes),
            scale: static (_, held) => Moved(RasmRhinoMotionKind.Scale, held.By, held.Plane, held.Axes),
            along: static (pools, held) => new RasmRhinoMotion {
                kind = RasmRhinoMotionKind.Along,
                plane = Plane.WorldXY,
                components = Run(held.By),
                rail = pools.Lowered(held.Rail),
                flags = held.Turns ? RasmRhinoMotionFlagBits.Turns : default,
            }) switch {
                var row => row with { origin = Lowered(motion.Origin.IfNone((Place)row.plane.Origin)), spans = Lowered(motion.Spans.Bind(static span => Seq(span.From, span.To))) },
            };

    private static RasmRhinoMotion Moved(RasmRhinoMotionKind kind, Parameter by, Plane plane, Axes axes) =>
        new() { kind = kind, plane = plane, axes = axes.Mask, components = Run(by) };

    private uint Lowered(Rail rail) =>
        lowering.Rails.TryGetValue(rail, out uint at) ? at
        : lowering.Rails[rail] = rails.Add(rail.Shape.Match(
                Left: curve => new RasmRhinoRail { geometry = Lowered(curve) },
                Right: path => new RasmRhinoRail { places = Lowered(path.Through), degree = path.Degree })
            with {
            from = Lowered(rail.From),
            to = Lowered(rail.To),
            flags = (rail.ByLength ? RasmRhinoRailFlagBits.ByLength : default) | (rail.Scale == NumberScale.Logarithmic ? RasmRhinoRailFlagBits.Logarithmic : default),
        });

    // --- [DRAGS]

    private static readonly Seq<(Func<DragPermits, bool> Holds, RasmRhinoDragFlagBits Flag)> Permissions = [
        (static held => held.ObjectSnap, RasmRhinoDragFlagBits.ObjectSnap),
        (static held => held.Ortho, RasmRhinoDragFlagBits.Ortho),
        (static held => held.TrackingLine, RasmRhinoDragFlagBits.TrackingLine),
        (static held => held.From, RasmRhinoDragFlagBits.From),
        (static held => held.Tab, RasmRhinoDragFlagBits.Tab),
        (static held => held.CurveMarks, RasmRhinoDragFlagBits.CurveMarks),
        (static held => held.OffObject, RasmRhinoDragFlagBits.OffObject),
    ];

    private RasmRhinoDrag Lowered(Drag drag) =>
        new() {
            constraint = drag.Constraint.Map(Lowered).IfNone(new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.None }),
            base_object = drag.BaseObject.Map(static held => new RasmRhinoObject { document = Optional(held.Document).Map(static document => document.RuntimeSerialNumber).IfNone(0u), id = held.ObjectId })
                .IfNone(default(RasmRhinoObject)),
            @base = Lowered(drag.Base.ToSeq()),
            distance = Lowered(drag.Distance.Map(static distance => (Scalar)distance).ToSeq()),
            motions = motions.Add(drag.Motions, Lowered),
            limits = Lowered(drag.Limits.Bind(static limit => Seq(limit.Low, limit.High))),
            joins = joins.Add(drag.Joins, join => new RasmRhinoJoin { when = Lowered(join.When), component = join.Of.First }),
            snaps = Lowered(drag.Snaps),
            snap_points = Lowered(drag.SnapPoints.Map(static at => (Place)at)),
            construction_points = Lowered(drag.ConstructionPoints.Map(static at => (Place)at)),
            previews = objects.Add([.. drag.Previews]),
            pressure = Indexed(drag.Pressure, static held => held.First),
            elevator = drag.Permits.Elevator,
            flags = Permissions.Fold(default(RasmRhinoDragFlagBits), (flags, row) => row.Holds(drag.Permits) ? flags | row.Flag : flags)
                    | drag.Constraint.Map(static held => held is DragConstraint.OnConstructionPlane plane
                        ? (plane.ThroughBase ? RasmRhinoDragFlagBits.ThroughBase : default) | (plane.ProjectsSnaps ? RasmRhinoDragFlagBits.ProjectsSnaps : default)
                        : default).IfNone(default(RasmRhinoDragFlagBits)),
        };

    private RasmRhinoConstraint Lowered(DragConstraint constraint) =>
        constraint.Switch(
            this,
            onLine: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Line, data = new() { line = held.Line } },
            onArc: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Arc, data = new() { arc = held.Arc } },
            onCircle: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Circle, data = new() { circle = held.Circle } },
            onPlane: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Plane, data = new() { plane = held.Plane } },
            onSphere: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Sphere, data = new() { sphere = held.Sphere } },
            onCylinder: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Cylinder, data = new() { cylinder = held.Cylinder } },
            onGeometry: static (pools, held) => new RasmRhinoConstraint {
                kind = RasmRhinoConstraintKind.Geometry,
                data = new() { geometry = pools.Lowered(held.Geometry) },
                offset = held.Offset,
                wire_density = held.WireDensity,
                face = held.Face,
            },
            onConstructionPlane: static (_, _) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.ConstructionPlane },
            onTargetPlane: static (_, _) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.TargetPlane },
            onVirtualPlane: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.VirtualPlane, data = new() { plane = held.Plane } });

    // --- [PRIMITIVES]

    private static readonly Seq<(Func<Primitive.Ruler, bool> Holds, RasmRhinoRulerFlagBits Flag)> Markings = [
        (static held => held.Labeled, RasmRhinoRulerFlagBits.Labels),
        (static held => held.Turned, RasmRhinoRulerFlagBits.Turned),
        (static held => held.Snaps, RasmRhinoRulerFlagBits.Snaps),
    ];

    private RasmRhinoPrimitive Lowered(Primitive primitive, uint label, Unicolour on, StyleEnvironment environment) =>
        primitive.Switch(
            (Pools: this, Label: label, On: on, StyleEnvironment: environment),
            geometry: static (state, held) => state.Pools.Lowered(held.Value, owned: false, state.Pools.Lowered(held.Fill, state.StyleEnvironment, state.On), held.Texture),
            built: static (state, held) => state.Pools.Lowered(state.Pools.lowering.Built[held], owned: true, default, None),
            sector: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Sector,
                fill = state.Pools.Lowered(held.Fill, state.StyleEnvironment, state.On),
                data = new() {
                    sector = new() {
                        plane = held.Plane,
                        origin = state.Pools.Lowered(held.Origin.IfNone((Place)held.Plane.Origin)),
                        inner = state.Pools.Lowered(held.Inner),
                        outer = state.Pools.Lowered(held.Outer),
                        from = state.Pools.Lowered(held.From),
                        to = state.Pools.Lowered(held.To),
                        start_arrow = held.Start,
                        end_arrow = held.End,
                    },
                },
            },
            path: static (state, held) => held.Through is [var at]
                ? state.Pools.Point(at)
                : new RasmRhinoPrimitive {
                    kind = RasmRhinoPrimitiveKind.Path,
                    fill = state.Pools.Lowered(held.Fill, state.StyleEnvironment, state.On),
                    data = new() {
                        path = new() {
                            places = state.Pools.Lowered(held.Through),
                            degree = held.Degree,
                            start_arrow = held.Start,
                            end_arrow = held.End,
                            flags = (held.Interpolated ? RasmRhinoPathFlagBits.Interpolated : default) | (held.Closed ? RasmRhinoPathFlagBits.Closed : default),
                        },
                    },
                },
            samples: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Path,
                data = new() {
                    path = new() {
                        samples = state.Pools.Lowered(held.Values.Map(static value => (Scalar)value)),
                        spans = state.Pools.Lowered(Seq(held.Across.From, held.Across.To, held.Along.From, held.Along.To)),
                        degree = 1,
                    },
                },
            },
            ruler: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Ruler,
                data = new() {
                    ruler = Faced(held.Facing) switch {
                        var faced => faced with {
                            drawn_from = state.Pools.Lowered(held.Drawn.Map(static drawn => drawn.From).IfNone(held.Rail.From)),
                            drawn_to = state.Pools.Lowered(held.Drawn.Map(static drawn => drawn.To).IfNone(held.Rail.To)),
                            graduations = state.Pools.graduations.Add(held.Graduations, state.Pools.Lowered),
                            rail = state.Pools.Lowered(held.Rail),
                            label_style = state.Label,
                            spacing = held.Spacing,
                            major = held.Major,
                            medium = held.Medium,
                            minor = held.Minor,
                            flags = Markings.Fold(faced.flags | held.Side.Flags, (flags, row) => row.Holds(held) ? flags | row.Flag : flags),
                        },
                    },
                },
            },
            shape: static (_, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Shape,
                data = new() {
                    shape = new() {
                        unit = held.Unit,
                        sweep = held.Sweep.Map(static sweep => new RasmRhinoSweep {
                            horizontal = sweep.Horizontal,
                            vertical = sweep.Vertical,
                            latitudes = sweep.Latitudes,
                            longitudes = sweep.Longitudes,
                            latitude_highlight = sweep.LatitudeHighlight.IfNone(0),
                            longitude_highlight = sweep.LongitudeHighlight.IfNone(0),
                        }).IfNone(default(RasmRhinoSweep)),
                        kind = held.Form.Kind,
                        flags = held.Form.Flags,
                    },
                },
            },
            label: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Label,
                data = new() {
                    label = new() {
                        at = state.Pools.Lowered(held.At),
                        readings = state.Pools.Lowered(held.Reading),
                        along = state.Pools.Lowered(held.Along.Map(static along => new Place(along.X, along.Y, along.Z)).ToSeq()),
                        offset = held.Offset,
                        priority = held.Priority,
                        horizontal = held.Horizontal,
                        vertical = held.Vertical,
                    },
                },
            },
            image: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Image,
                data = new() {
                    image = held.Of.Switch(
                            state.Pools,
                            svg: static (pools, svg) => new RasmRhinoImage { svg = pools.Lowered(svg.Text) },
                            pixels: static (pools, pixels) => new RasmRhinoImage { image = pools.Acquired(pixels) })
                        with { at = state.Pools.Lowered(held.At), width = state.Pools.Lowered(held.Width), height = state.Pools.Lowered(held.Height) },
                },
            },
            @object: static (_, held) => new RasmRhinoPrimitive { kind = RasmRhinoPrimitiveKind.Object, data = new() { @object = held.Id } });

    private RasmRhinoPrimitive Lowered(GeometryBase geometry, bool owned, RasmRhinoRange fill, Option<string> texture) {
        if (geometry is not Point point)
            return new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Geometry,
                fill = fill,
                data = new() { geometry = new() { geometry = Crossed(geometry, owned), texture = texture.Map(Lowered).IfNone(default(RasmRhinoRange)) } },
            };
        if (owned)
            retired.Add(point);
        return Point(point.Location);
    }

    private RasmRhinoHandle Acquired(DisplayImage.Pixels pixels) =>
        images.Find(pixels).IfNone(() => {
            lowering.Faults.Add(Fault.Of(RhinoReason.Missing, pixels));
            return default;
        });

    private RasmRhinoPrimitive Point(Place at) => new() { kind = RasmRhinoPrimitiveKind.Point, data = new() { point = Lowered(at) } };

    private RasmRhinoRange Lowered(Option<Gradient> fill, StyleEnvironment environment, Unicolour on) => gradients.Add(fill.ToSeq(), gradient => this.Fill(gradient, environment, on).IfFail(error => {
        lowering.Faults.Add(error);
        return default;
    }));

    private RasmRhinoGraduation Lowered(Graduation graduation) =>
        new() { step = graduation.Step, marks = Lowered(graduation.Marks), divisions = (uint)graduation.Divisions, format = Lowered(graduation.Format, -1) };

    private static RasmRhinoRuler Faced(RulerFacing facing) =>
        facing.Switch(
            view: static _ => new RasmRhinoRuler { plane = Plane.WorldXY },
            normal: static _ => new RasmRhinoRuler { plane = Plane.WorldXY, flags = RasmRhinoRulerFlagBits.FacesNormal },
            @in: static held => new RasmRhinoRuler { plane = held.Plane, flags = RasmRhinoRulerFlagBits.FacesPlane });

    // --- [PANELS]

    private void Lowered(LaidPanel laid) {
        PanelPlacement placement = laid.Panel.Placement;
        uint at = panels.Add(new RasmRhinoPanel {
            tracked = Lowered(placement.Tracked.ToSeq()),
            dismissed = Indexed(placement.Dismissed, static edit => edit.Index),
            style = laid.Style,
            width = laid.Panel.Width,
            inset_x = placement.Inset.Width,
            inset_y = placement.Inset.Height,
            horizontal = placement.Horizontal,
            vertical = placement.Vertical,
            flags = (placement.FillsWidth ? RasmRhinoPanelFlagBits.FillsWidth : default) | (placement.AtPointer ? RasmRhinoPanelFlagBits.AtPointer : default),
        });
        foreach ((LaidRow row, int index) in laid.Rows.Map(static (row, index) => (row, index))) {
            RasmRhinoScalar shown = Lowered(row.Row.Shown.IfNone(1d));
            RasmRhinoScalar extent = styles.Rows[(int)row.Style].states[(int)RasmRhinoStyleState.Idle].extent;
            cells.Add(row.Cells, cell => cell with { shown = shown, extent = extent, panel = at, row = (uint)index });
        }
    }

    // --- [GEOMETRY]

    private uint Crossed(GeometryBase geometry, bool owned) =>
        Crossed(geometry, held => new Crossing(held, Interop.NativeGeometryConstPointer(geometry), owned ? None : Digest(geometry), owned));

    private uint Crossed(ViewportInfo viewport) => Crossed(viewport, held => new Crossing(held, Interop.NativeNonConstPointer(viewport), None, Owned: false));

    private uint Crossed(CommonObject held, Func<CommonObject, Crossing> crossing) {
        if (lowering.Crossings.IndexOf(held) is var at and >= 0)
            return (uint)at;
        lowering.Crossings.Add(held, crossing(held));
        return (uint)lowering.Crossings.Count - 1u;
    }

    private static Option<uint> Digest(GeometryBase geometry) =>
        geometry.DataCRC(0u) switch {
            var crc when crc is not 0u || geometry.DataCRC(1u) is not 1u => Some(crc),
            _ => None,
        };

    // --- [CROSSING]

    public bool Same(DisplayPools other) => Shaped(other) && Values.Same(other.Values);

    public bool Shaped(DisplayPools other) =>
        Shapes.Zip(other.Shapes).All(static pair => pair.First.Same(pair.Second))
        && Pool.Equal(in header, in other.header)
        && lowering.Crossings.Count == other.lowering.Crossings.Count
        && lowering.Crossings.Values.Zip(other.lowering.Crossings.Values).All(static pair => pair.First.Keeps(pair.Second));

    public RasmRhinoStatus Add(RasmRhinoSession* session, RasmRhinoDisplayCallbacks callbacks, RasmRhinoHandle* list) {
        nint handle = (nint)list;
        return Pinned(session, [], (native, rows) => NativeMethods.rasm_rhino_display_list_add(native, rows, callbacks, (RasmRhinoHandle*)handle));
    }

    public RasmRhinoStatus Define(RasmRhinoSession* session, RasmRhinoHandle list, DisplayPools prior) =>
        Same(prior) ? RasmRhinoStatus.Done : Pinned(session, prior.lowering.Crossings.Values, (native, rows) => NativeMethods.rasm_rhino_display_list_define(native, list, rows));

    private RasmRhinoStatus Pinned(RasmRhinoSession* session, IReadOnlyList<Crossing> kept, Entry<RasmRhinoDisplayList> entry) {
        IReadOnlyList<Crossing> crossings = lowering.Crossings.Values;
        using SpanOwner<nint> pointers = SpanOwner<nint>.Allocate(crossings.Count);
        for (int at = 0; at < crossings.Count; at++)
            pointers.Span[at] = at < kept.Count && crossings[at].Keeps(kept[at]) ? 0 : crossings[at].Pointer;
        fixed (RasmRhinoComponent* component = components.Rows)
        fixed (double* value = Values.Rows)
        fixed (RasmRhinoOperation* operation = operations.Rows)
        fixed (RasmRhinoScalar* scalar = Scalars.Rows)
        fixed (RasmRhinoPiece* piece = pieces.Rows)
        fixed (RasmRhinoFormat* format = formats.Rows)
        fixed (RasmRhinoGraduation* graduation = graduations.Rows)
        fixed (RasmRhinoStop* stop = Stops.Rows)
        fixed (RasmRhinoGradient* gradient = gradients.Rows)
        fixed (RasmRhinoStyle* style = styles.Rows)
        fixed (RasmRhinoFont* font = Fonts.Rows)
        fixed (RasmRhinoReadingRun* reading = readings.Rows)
        fixed (RasmRhinoRail* rail = rails.Rows)
        fixed (RasmRhinoMotion* motion = motions.Rows)
        fixed (RasmRhinoJoin* join = joins.Rows)
        fixed (RasmRhinoDrag* drag = drags.Rows)
        fixed (RasmRhinoPrimitive* primitive = primitives.Rows)
        fixed (RasmRhinoPart* part = parts.Rows)
        fixed (RasmRhinoCell* cell = cells.Rows)
        fixed (RasmRhinoPanel* panel = panels.Rows)
        fixed (RasmRhinoKeyEdit* key = keys.Rows)
        fixed (Guid* id = objects.Rows)
        fixed (RasmRhinoRange* text = texts.Rows)
        fixed (char* character = characters.Rows)
        fixed (nint* geometry = pointers.Span) {
            RasmRhinoDisplayList rows = header with {
                components = component,
                component_count = (nuint)components.Rows.Length,
                values = value,
                value_count = (nuint)Values.Rows.Length,
                operations = operation,
                operation_count = (nuint)operations.Rows.Length,
                scalars = scalar,
                scalar_count = (nuint)Scalars.Rows.Length,
                pieces = piece,
                piece_count = (nuint)pieces.Rows.Length,
                formats = format,
                format_count = (nuint)formats.Rows.Length,
                graduations = graduation,
                graduation_count = (nuint)graduations.Rows.Length,
                stops = stop,
                stop_count = (nuint)Stops.Rows.Length,
                gradients = gradient,
                gradient_count = (nuint)gradients.Rows.Length,
                styles = style,
                style_count = (nuint)styles.Rows.Length,
                fonts = font,
                font_count = (nuint)Fonts.Rows.Length,
                readings = reading,
                reading_count = (nuint)readings.Rows.Length,
                rails = rail,
                rail_count = (nuint)rails.Rows.Length,
                motions = motion,
                motion_count = (nuint)motions.Rows.Length,
                joins = join,
                join_count = (nuint)joins.Rows.Length,
                drags = drag,
                drag_count = (nuint)drags.Rows.Length,
                primitives = primitive,
                primitive_count = (nuint)primitives.Rows.Length,
                parts = part,
                part_count = (nuint)parts.Rows.Length,
                cells = cell,
                cell_count = (nuint)cells.Rows.Length,
                panels = panel,
                panel_count = (nuint)panels.Rows.Length,
                keys = key,
                key_count = (nuint)keys.Rows.Length,
                objects = id,
                object_count = (nuint)objects.Rows.Length,
                texts = text,
                text_count = (nuint)texts.Rows.Length,
                characters = (ushort*)character,
                character_count = (nuint)characters.Rows.Length,
                geometries = (void**)geometry,
                geometry_count = (nuint)lowering.Crossings.Count,
            };
            RasmRhinoStatus status = entry(session, &rows);
            GC.KeepAlive(lowering.Crossings);
            return status;
        }
    }

    // --- [LIFECYCLE]

    public Unit Clear() {
        foreach (Pool pool in All)
            pool.Clear();
        retired.AddRange(lowering.Crossings.Values.Where(static crossing => crossing.Owned).Select(static crossing => crossing.Held));
        lowering = new();
        header = default;
        Transition = default;
        return unit;
    }

    public void Dispose() {
        foreach (Pool pool in All)
            pool.Dispose();
        foreach (CommonObject held in retired.Concat(lowering.Crossings.Values.Where(static crossing => crossing.Owned).Select(static crossing => crossing.Held)))
            held.Dispose();
    }
}
