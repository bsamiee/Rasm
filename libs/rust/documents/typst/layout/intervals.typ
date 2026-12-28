#import "scales.typ": scale

// --- [OPERATIONS] ----------------------------------------------------------------------

#let intervals(
  rows,
  domain: auto,
  reference: none,
  tolerance: none,
  format: auto,
  scale-options: (:),
  missing: [No data],
  reference-label: [Reference],
  tolerance-label: [Tolerance],
  ink: luma(22%),
  guide: luma(54%),
  band: luma(89%),
) = context {
  let ordered = bounds => if bounds != none { bounds.sorted() }
  let tolerance = ordered(tolerance)
  let rows = rows.map(row => (estimate: none, detail: none) + row + (bounds: ordered(row.at("bounds", default: none)),))
  let values = ((reference, tolerance) + rows.map(row => (row.estimate, row.bounds))).flatten().filter(value => value != none)
  let axis = if domain != auto or values != () {
    scale(values, (0%, 100%), ..((domain: domain, format: format) + scale-options + (ticks: (),)))
  }
  let limits = if axis != none { axis.domain.sorted() }
  let read = if axis != none { axis.format }

  // --- [MARKS]

  let mark(values, height, breadth, fill) = if limits != none and values != none {
    let (low, high) = if type(values) == array { values } else { (values, values) }
    let first = calc.max(low, limits.first())
    let last = calc.min(high, limits.last())
    if first <= last {
      let positions = (first, last).map(axis.map)
      if none not in positions {
        let (from, to) = positions.sorted()
        (from, to - from, height, breadth, fill)
      }
    }
  }
  let guides = (
    mark(tolerance, 0.82, 0, band),
    if limits != none { (0%, 100%, 0.06, 0, guide) },
    mark(reference, 0.82, 0.07, guide),
  )

  // --- [LABELS]

  let read-range = bounds => bounds.map(read).join([–])
  let observations = rows.map(row => {
    let detail = if row.detail != none { row.detail } else if row.estimate == none and row.bounds == none {
      missing
    } else if row.estimate == none { read-range(row.bounds) } else if row.bounds == none {
      read(row.estimate)
    } else { [#read(row.estimate) (#read-range(row.bounds))] }
    let marks = guides + (mark(row.bounds, 0.16, 0.12, ink), mark(row.estimate, 0.44, 0.44, ink))
    (row.label, detail, marks.filter(mark => mark != none))
  })
  let legend = (
    if reference != none { [#reference-label #read(reference)] },
    if tolerance != none { [#tolerance-label #read-range(tolerance)] },
  ).filter(it => it != none).join([ · ], default: [])
  let ticks = if axis != none { axis.domain.map(read) }

  // --- [RENDERING]

  if target() == "html" {
    let pair = (left, right, axis: false) => {
      let style = (style: "display:flex;justify-content:space-between;flex-wrap:wrap;gap:.15em .75em",)
      let side = body => html.elem("div", attrs: if axis { (dir: "auto") } else { (:) }, body)
      html.elem("div", attrs: style + if axis { (dir: "ltr") } else { (:) }, side(left) + side(right))
    }
    let em = value => str(value) + "em"
    let percent = value => str(value / 1%) + "%"
    let track = marks => html.elem("div", attrs: (aria-hidden: "true", style: "position:relative;height:1em;margin-inline:.25em"), marks.map(((start, extent, height, breadth, fill)) => {
      let style = (
        "position:absolute;top:50%;transform:translateY(-50%)",
        "left:calc(" + percent(start) + " - " + em(breadth / 2) + ")",
        "width:calc(" + percent(extent) + " + " + em(breadth) + ")",
        "height:" + em(height),
        "border-radius:" + em(height / 2),
        "background:" + fill.to-hex(),
      ).join(";")
      html.elem("span", attrs: (style: style))
    }).join())
    html.elem("div", {
      html.elem("ul", attrs: (role: "list", style: "list-style:none;padding:0;margin:0;display:grid;gap:.4em"), observations.map(((label, detail, marks)) => {
        html.elem("li", {
          pair(label, detail)
          if limits != none { track(marks) }
        })
      }).join())
      if ticks != none { pair(..ticks, axis: true) }
      if legend != [] { html.elem("div", legend) }
    })
  } else {
    layout(size => {
      let pair = (first, last) => grid(columns: (auto, 1fr, auto), column-gutter: 0.375em, align: (start, center, end), first, [], last)
      let rows = observations.map(((label, detail, marks)) => (pair(label, detail), marks))
      let axis = if ticks == none { [] } else {
        let direction = text.dir
        set text(dir: ltr)
        pair(..ticks.map(tick => text(dir: direction, tick)))
      }
      let width = if size.width == calc.inf * 1pt {
        calc.max(12em.to-absolute(), ..(rows.map(((readout, _)) => readout) + (axis, legend)).map(pane => measure(pane).width))
      } else { size.width }
      let side = calc.min(width / 2, 0.25em.to-absolute())
      let span-width = width - 2 * side
      let track = marks => pdf.artifact(block(width: width, height: 1em, marks.map(((start, extent, height, breadth, fill)) => {
        place(left + horizon, dx: side + start * span-width - breadth * 0.5em, box(
          width: extent * span-width + breadth * 1em,
          height: height * 1em,
          radius: height * 0.5em,
          fill: fill,
        ))
      }).join()))
      rows.map(((readout, marks)) => block(width: width, breakable: false, below: 0.4em, {
        readout
        if limits != none { track(marks) }
      })).join()
      if ticks != none { block(width: width, axis) }
      if legend != [] { block(above: 0.25em, legend) }
    })
  }
}
