#let (accumulate, series, plot) = {
  import "scales.typ": scale

  let defined(value) = if type(value) != float or not (value.is-nan() or value.is-infinite()) { value }
  let endpoints(interval) = if interval != none {
    let (start, end) = interval
    (defined(start), defined(end))
  }
  let complete(pair) = if pair != none and not pair.contains(none) { pair }
  let coordinate(row, axis) = row.at(if type(row) == dictionary { ("x", "y").at(axis) } else { axis }, default: none)

  let accumulate(rows, step, by: row => auto, start: 0) = {
    let ends = ()
    () + for record in rows {
      let key = if record != none { defined(by(record)) }
      let interval = if key != none {
        let index = ends.position(pair => pair.first() == key)
        let prior = if index == none { start } else { ends.at(index).last() }
        let interval = complete(endpoints(step(prior, record)))
        if interval != none {
          let entry = (key, interval.last())
          if index == none { ends.push(entry) } else { ends.at(index) = entry }
          interval
        }
      }
      ((record: record, interval: interval),)
    }
  }

  let series(
    rows,
    x: row => coordinate(row, 0),
    y: row => coordinate(row, 1),
    interval: row => none,
    along: ttb,
    group: row => none,
    label: none,
    clip: true,
    mark: marks => (marks.line)() + (marks.points)(row => circle(radius: 1pt, fill: black), isolated: true),
  ) = (
    label: label, clip: clip, mark: mark, along: int(along.axis() == ttb.axis()),
    data: rows.map(row => if row == none {
      (record: row, x: none, y: none, interval: none, group: none)
    } else {
      (record: row, x: defined(x(row)), y: defined(y(row)),
        interval: endpoints(interval(row)), group: defined(group(row)))
    }),
  )

  let at((x, y), body) = place(top + left, dx: x, dy: y, body)

  let marks(layer, axes, size) = {
    let cross = 1 - layer.along
    let orient(pair) = if cross == 0 { pair } else { pair.rev() }
    let slot = axes.at(cross).slot
    let project(point, group: none) = complete(axes.zip(point).enumerate().map(((dimension, (axis, value))) => {
      if dimension == cross { (axis.center)(value, group) } else { (axis.center)(value, none) }
    }))
    let invert(point) = axes.zip(point).map(((axis, position)) => (axis.invert)(position))
    let records = layer.data.map(row => {
      let anchor = coordinate(row, cross)
      let locate(value) = project(orient((anchor, value)), group: row.group)
      row + (point: locate(coordinate(row, layer.along)), slot: slot(anchor, group: row.group),
        bounds: if row.interval != none { complete(row.interval.map(locate)) })
    })
    let runs(select) = records.map(select).split(none).filter(run => run.len() > 0)
    let connect(points) = points.slice(1).map(curve.line)
    let path(points, interpolate) = (curve.move(points.first()),) + interpolate(points)
    let trace(select, sketch, ..style) = {
      let commands = runs(select).filter(run => run.len() > 1).map(sketch).flatten()
      if commands != () { at((0pt, 0pt), curve(..style, ..commands)) }
    }
    let line(select: row => row.point, interpolate: connect, ..style) = trace(
      select, run => path(run, interpolate), ..style,
    )
    let band(fill: gray.lighten(70%), interpolate: connect, ..style) = trace(row => row.bounds, run => {
      let first = run.map(bounds => bounds.first())
      let second = run.map(bounds => bounds.last()).rev()
      path(first, interpolate) + (curve.line(second.first()),) + interpolate(second) + (curve.close(),)
    }, fill: fill, ..style)
    let bars(width: 80%, draw: auto, ..style) = records.filter(row => row.bounds != none and row.slot != none).map(row => {
      let (left, right) = row.slot
      let (start, end) = row.bounds.map(point => point.at(layer.along)).sorted()
      let width = width + 0pt + 0%
      let thickness = width.length.to-absolute() + width.ratio * (right - left)
      let (width, height) = orient((thickness, end - start))
      let size = (width: width, height: height)
      let left = (left + right - thickness) / 2
      at(orient((left, start)), if draw == auto { rect(..size, ..style) } else { draw(row, size) })
    }).join()
    let points(draw, isolated: false) = runs(row => if row.point != none { row })
      .filter(run => not isolated or run.len() == 1).flatten().map(row => {
      let (x, y) = row.point
      let body = draw(row)
      let (width, height) = measure(body)
      at((x - width / 2, y - height / 2), body)
    }).join()
    (layer.mark)((records: records, project: project, invert: invert, slot: slot,
      size: size, runs: runs, line: line, band: band, bars: bars, points: points))
  }

  let display(value) = if type(value) == datetime { [#value.display()] } else { [#value] }

  let bands(values, (start, end), domain: auto, ticks: auto, count: auto, format: auto) = {
    let domain = (if domain == auto { values } else { domain }).dedup()
    let count = if count == auto { domain.len() } else { calc.min(domain.len(), calc.max(0, count)) }
    let step = (end - start) / calc.max(1, domain.len())
    (
      domain: domain,
      map: sample => {
        let index = domain.position(value => value == sample)
        if index != none { start + (index + 0.5) * step }
      },
      invert: position => {
        let offset = (position - start) / step
        if domain != () and offset >= 0 and offset <= domain.len() {
          domain.at(calc.min(domain.len() - 1, int(calc.floor(offset))), default: none)
        }
      },
      width: calc.max(step, -step),
      ticks: if type(ticks) == function { ticks(domain, count) } else if ticks != auto { ticks } else {
        range(count).map(index => domain.at(int(calc.floor((index + 0.5) * domain.len() / count))))
      },
      format: if format == auto { display } else { format },
    )
  }

  let viewport(axis, positions, groups, factor, extent) = {
    let span = if "width" in axis { axis.width } else {
      positions.sorted().windows(2).fold(extent, (span, (a, b)) => if a < b { calc.min(span, b - a) } else { span })
    }
    let scale(position) = if position != none {
      let position = position * factor
      if defined(position.pt()) != none { position }
    }
    let slot(value, group: none) = {
      let position = (axis.map)(value)
      let index = if group != none { groups.position(current => current == group) }
      if position != none and (group == none or index != none) {
        let (start, step) = if group == none { (0pt, span) } else { (index * span / groups.len(), span / groups.len()) }
        let start = position - span / 2 + start
        complete((scale(start), scale(start + step)))
      }
    }
    (
      slot: slot,
      center: (value, group) => if group == none { scale((axis.map)(value)) } else {
        let edges = slot(value, group: group)
        if edges != none { edges.first() / 2 + edges.last() / 2 }
      },
      invert: position => (axis.invert)(position / factor),
    )
  }

  let separated(ticks, dimension, gap) = ticks.map(tick => {
      let half = tick.size.at(dimension) / 2
      (start: tick.pos - half, end: tick.pos + half + gap, tick: tick)
    }).sorted(key: interval => interval.end)
    .fold((end: none, ticks: ()), (state, interval) => {
      if state.end == none or interval.start >= state.end {
        (end: interval.end, ticks: state.ticks + (interval.tick,))
      } else { state }
    }).ticks

  let plot(
    ..sources,
    x: (:),
    y: (:),
    width: auto,
    height: 12em,
    gap: 0.35em,
    stroke: 0.55pt,
    alt: none,
    fallback: auto,
  ) = context {
    let layers = sources.pos().map(layer => if type(layer) == array { series(layer) } else { layer })
    let data = layers.map(layer => layer.data.map(row => row + (along: layer.along,))).flatten()
    let samples(index) = data.map(row => {
      let value = coordinate(row, index)
      let interval = complete(row.interval)
      if row.along != index { (value,) } else if coordinate(row, 1 - index) != none {
        (value,) + if interval != none { interval } else { () }
      } else { () }
    }).join(default: ())
    let axis(samples, options, extent) = {
      let (label, grid, value, kind, ..settings) = (label: none, grid: none, value: display, kind: auto) + options
      let values = samples.filter(sample => sample != none)
      let domain = settings.at("domain", default: auto)
      let first = (if domain == auto { values } else { domain }).at(0, default: none)
      let discrete = kind == "band" or (kind == auto and type(first) not in (none, int, float, decimal, datetime))
      let axis = if discrete { bands(values, extent, ..settings) } else { scale(values, extent, kind: kind, ..settings) }
      let map(sample) = if defined(sample) != none {
        let position = (axis.map)(sample)
        if position != none and defined(position.pt()) != none { position }
      }
      axis + (map: map, label: label, grid: grid, value: value)
    }
    let height = height.to-absolute()
    let horizontal = axis(samples(0), x, (0pt, 1pt))
    let vertical = axis(samples(1), y, (height, 0pt))
    let gap = gap.to-absolute()

    let chart = layout(available => {
      let tick-labels(axis, limit) = axis.ticks.map(value => {
        let pos = (axis.map)(value)
        if pos != none and 0pt <= pos and pos <= limit {
          let body = text(0.82em, (axis.format)(value))
          (pos: pos, body: body, size: measure(body))
        }
      }).filter(tick => tick != none)
      let x-ticks = tick-labels(horizontal, 1pt)
      let y-ticks = tick-labels(vertical, height)
      let y-title = if vertical.label != none { rotate(-90deg, reflow: true, vertical.label) }
      let y-title-size = measure([#y-title])
      let max-size(ticks, dimension) = calc.max(0pt, ..ticks.map(tick => tick.size.at(dimension)))
      let y-gutter = max-size(y-ticks, "width") + 2 * gap
      let y-title-width = y-title-size.width + if y-title != none { gap } else { 0pt }
      let left-inset = calc.max(max-size(x-ticks, "width") / 2, y-gutter + y-title-width)
      let right-inset = max-size(x-ticks, "width") / 2
      let edge-inset = calc.max(max-size(y-ticks, "height"), y-title-size.height - height) / 2
      let width-base = if available.width.pt().is-infinite() { 2 * height + left-inset + right-inset } else { available.width }
      let relative-width = if width == auto { 100% } else { width } + 0pt + 0%
      let outer-width = relative-width.length.to-absolute() + relative-width.ratio * width-base
      let plot-width = calc.max(1pt, outer-width - left-inset - right-inset)
      let x-title = if horizontal.label != none {
        block(width: plot-width, spacing: 0pt, align(center, horizontal.label))
      }
      let x-title-height = measure([#x-title]).height + if x-title != none { gap } else { 0pt }
      let x-position(value) = value / 1pt * plot-width
      let axes = ((horizontal, plot-width / 1pt, 1pt), (vertical, 1, height)).enumerate()
        .map(((index, (axis, factor, extent))) => {
          let slots = data.filter(row => row.along != index).map(row => ((axis.map)(coordinate(row, index)), row.group))
            .filter(((position, _)) => position != none)
          let groups = slots.map(pair => pair.last()).filter(group => group != none).dedup()
          viewport(axis, slots.map(pair => pair.first()), groups, factor, extent)
        })
      let x-ticks = x-ticks.map(tick => tick + (pos: x-position(tick.pos),))
      let x-gutter = max-size(x-ticks, "height") + 2 * gap
      let baseline = edge-inset + height
      let size = (width: plot-width, height: height)

      let grid(axis, ticks, across) = if axis.grid != none {
        ticks.map(tick => {
          let (point, end) = across(tick.pos)
          at(point, line(end: end, stroke: axis.grid))
        }).join()
      }
      let x-grid = grid(horizontal, x-ticks, pos => ((left-inset + pos, edge-inset), (0pt, height)))
      let y-grid = grid(vertical, y-ticks, pos => ((left-inset, edge-inset + pos), (plot-width, 0pt)))
      let ruler = if stroke != none {
        at((left-inset, edge-inset), line(end: (0pt, height), stroke: stroke))
        at((left-inset, baseline), line(end: (plot-width, 0pt), stroke: stroke))
        x-ticks.map(tick => at((left-inset + tick.pos, baseline), line(end: (0pt, gap), stroke: stroke))).join()
        y-ticks.map(tick => at((left-inset - gap, edge-inset + tick.pos), line(end: (gap, 0pt), stroke: stroke))).join()
      }
      let x-labels = separated(x-ticks, "width", gap).map(tick =>
        at((left-inset + tick.pos - tick.size.width / 2, baseline + 2 * gap), tick.body))
      let y-labels = separated(y-ticks, "height", gap).map(tick =>
        at((left-inset - 2 * gap - tick.size.width, edge-inset + tick.pos - tick.size.height / 2), tick.body))

      block(width: plot-width + left-inset + right-inset,
        height: baseline + calc.max(edge-inset, x-gutter + x-title-height),
        breakable: false, spacing: 0pt, {
          x-grid + y-grid
          layers.map(layer => at((left-inset, edge-inset), block(
            ..size, clip: layer.clip, spacing: 0pt, marks(layer, axes, size),
          ))).join()
          ruler + x-labels.join() + y-labels.join()
          at((left-inset, baseline + x-gutter + gap), [#x-title])
          at((left-inset - y-gutter - y-title-width, edge-inset + (height - y-title-size.height) / 2), [#y-title])
        },
      )
    })

    if target() == "paged" {
      if alt == none { chart } else { figure(chart, numbering: none, alt: alt) }
    } else {
      let accessible = if fallback == auto {
        let value(axis, sample) = if sample == none { [—] } else {
          let body = (axis.value)(sample)
          [#body]
        }
        let datasets = layers.map(layer => {
          let axes = (horizontal, vertical)
          let columns = axes.enumerate().map(((index, axis)) => {
            if layer.along != index or layer.data.any(row => coordinate(row, index) != none) {
              let heading = if axis.label == none { ([x], [y]).at(index) } else { axis.label }
              (heading, row => value(axis, coordinate(row, index)))
            }
          }).filter(column => column != none) + (if layer.data.any(row => row.group != none) {
            (([Group], row => value((value: display,), row.group)),)
          }) + (if layer.data.any(row => row.interval != none) {
            let axis = axes.at(layer.along)
            (
              ([Start], row => value(axis, if row.interval != none { row.interval.first() })),
              ([End], row => value(axis, if row.interval != none { row.interval.last() })),
            )
          })
          let headings = columns.map(column => column.first())
          let cells = layer.data.map(row => columns.map(column => (column.last())(row))).flatten()
          [#layer.label #table(columns: headings.len(), table.header(..headings), ..cells)]
        }).join()
        html.elem("details", [#html.elem("summary")[Chart data] #datasets])
      } else { fallback }
      html.elem("figure", {
        html.elem("div", attrs: ("aria-hidden": "true", style: "overflow-x: auto"), html.frame(chart))
        accessible
        if alt != none { html.elem("figcaption", [#alt]) }
      })
    }
  }

  (accumulate, series, plot)
}
