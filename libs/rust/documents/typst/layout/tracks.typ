#let tracks = {
  import "css.typ": dimension, direction

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [SIZING]

  let sizes(value) = {
    if type(value) == array { value + (auto,) * calc.max(0, 1 - value.len()) }
    else if type(value) == int { (auto,) * calc.max(1, value) }
    else { (value,) }
  }

  let css-track(value) = {
    if value == auto { "auto" }
    else if type(value) == fraction { "minmax(0," + str(value / 1fr) + "fr)" }
    else { dimension(value) }
  }

  // --- [CELL_PLACEMENT]

  let origin(value) = if value == auto { 0 } else { value }
  let span(cell, count) = calc.min(cell.colspan, count - origin(cell.x))

  let positioned(cell, x, y, colspan) = {
    if (x, y, colspan) == (cell.x, cell.y, cell.colspan) { return cell.node }
    let fields = cell.node.fields()
    let body = fields.remove("body")
    let marker = fields.remove("label", default: none)
    let node = grid.cell(..(fields + (x: x, y: y, colspan: colspan)), body)
    if marker == none { node } else { [#node#marker] }
  }

  let place-cells(cells, count, emit) = {
    let placed = (:)
    let cursor = (x: 0, y: 0)
    for cell in cells {
      let width = span(cell, count)
      let rows(y) = range(y, y + cell.rowspan)
      let fits(x, y) = rows(y).all(row => placed.at(str(row), default: ()).all(
        ((from, to)) => x + width <= from or to <= x
      ))
      let slot(y, from) = {
        if cell.x == auto { range(from, count - width + 1).find(x => fits(x, y)) }
        else if fits(cell.x, y) { cell.x }
      }
      let row = if cell.y != auto { cell.y }
      else { cursor.y + int(cell.x != auto and cell.x < cursor.x) }
      let from = if cell.y == auto and row == cursor.y { cursor.x } else { 0 }
      let column = if cell.y != auto and cell.x != auto { cell.x } else { slot(row, from) }
      while column == none and cell.y == auto {
        row += 1
        column = slot(row, 0)
      }
      if column == none {
        (emit(cell, cell.x, cell.y, width),)
      } else {
        for y in rows(row) {
          let key = str(y)
          placed.insert(key, placed.at(key, default: ()) + ((column, column + width),))
        }
        if cell.y == auto { cursor = (x: column + width, y: row) }
        (emit(cell, column, row, width),)
      }
    }
  }

  // --- [RENDERING]

  let html-cell(cell) = {
    let start(value) = if value == auto { "auto" } else { str(value + 1) }
    let room = if cell.x == auto { "var(--columns)" } else { "calc(var(--columns) - " + str(cell.x) + ")" }
    let style = (
      "min-inline-size:0",
      "grid-column:" + start(cell.x) + " / span min(" + str(cell.colspan) + "," + room + ")",
      "grid-row:" + start(cell.y) + " / span " + str(cell.rowspan),
    ).join(";")
    let marker = cell.node.at("label", default: none)
    [#html.elem("div", attrs: (style: style), cell.node.body)#marker]
  }

  let render-html(cells, rows, authored, adaptive, count, required, gutter, minimum) = {
    let row-sizes = sizes(rows).map(css-track)
    let gap = dimension(gutter)
    let responsive = adaptive and count > required
    let count = if responsive {
      let room = "(100cqi + " + gap + ")"
      let step = dimension(minimum + gutter, unit: "cqi")
      let limit = str(count)
      "clamp(" + str(required) + ",round(down,calc(" + room + " / max(" + step + "," + room + " / " + limit + ",1px)))," + limit + ")"
    } else { str(count) }
    let template = if adaptive { "repeat(var(--columns),minmax(0,1fr))" } else { authored.map(css-track).join(" ") }
    let style = (
      "display:grid",
      "--columns:" + count,
      "grid-template-columns:" + template,
      "grid-template-rows:" + row-sizes.join(" "),
      "grid-auto-rows:" + row-sizes.last(),
      "gap:" + gap,
    ).join(";")
    let body = html.elem("div", attrs: (dir: direction(), style: style), cells.map(html-cell).join())
    if responsive { html.elem("div", attrs: (style: "container-type:inline-size"), body) } else { body }
  }

  let tracks(panels, columns: auto, rows: auto, minimum: 14em, gutter: 1em) = context {
    if panels.len() == 0 { return }
    let cells = panels.map(panel => {
      let node = if type(panel) == content and panel.func() == grid.cell { panel } else { grid.cell(panel) }
      (
        node: node,
        x: node.at("x", default: auto),
        y: node.at("y", default: auto),
        colspan: node.at("colspan", default: 1),
        rowspan: node.at("rowspan", default: 1),
      )
    })
    let ordered = cells.sorted(key: cell => int(cell.y == auto) + int(auto in (cell.x, cell.y)))
    let anchored = ordered.filter(cell => cell.y != auto)
    let required = calc.max(..cells.map(cell => origin(cell.x) + 1))
    let required = if anchored.any(cell => cell.x == auto) {
      let upper = calc.max(..anchored.map(cell => origin(cell.x) + cell.colspan)) + anchored.map(cell => cell.colspan).sum()
      calc.max(required, ..place-cells(anchored, upper, (cell, x, _, width) => int(cell.x == auto) * (origin(x) + width)))
    } else { required }
    let adaptive = columns == auto or type(columns) == int
    let authored = if adaptive { () } else {
      let widths = sizes(columns)
      widths + (auto,) * calc.max(0, required - widths.len())
    }
    let demand = calc.max(required, cells.map(cell => cell.colspan).sum(), ..cells.map(cell => origin(cell.x) + cell.colspan))
    let count = if columns == auto { demand }
    else if adaptive { calc.clamp(columns, required, demand) }
    else { authored.len() }
    let gutter = calc.max(0pt, gutter.to-absolute())
    let minimum = minimum + 0pt + 0%
    let minimum = minimum.length.to-absolute() + minimum.ratio

    if target() == "html" {
      return render-html(cells, rows, authored, adaptive, count, required, gutter, minimum)
    }

    let simple = cells.all(cell => cell.x == auto and cell.y == auto and cell.colspan == 1 and cell.rowspan == 1)
    let place(widths) = {
      let entries = if simple { cells.map(cell => cell.node) } else { place-cells(ordered, widths.len(), positioned) }
      grid(columns: widths, rows: rows, gutter: gutter, ..entries)
    }
    if not adaptive { return place(authored) }

    layout(size => {
      if not size.width.pt().is-infinite() {
        let step = minimum.length + minimum.ratio * size.width + gutter
        let fit = if step > 0pt { calc.floor(calc.min(count, (size.width + gutter) / step)) } else { count }
        return place((1fr,) * calc.max(required, fit))
      }

      let widths = cells.map(cell => {
        let inset = cell.node.at("inset", default: auto)
        measure(if inset == auto { cell.node.body } else { block(inset: inset, cell.node.body) }).width
      })
      for tracks in range(count, required - 1, step: -1) {
        let space = 100% - minimum.ratio * tracks
        let base = minimum.length + minimum.ratio * gutter * (tracks - 1)
        if space <= 0% and base > 0pt and tracks > required { continue }
        let natural = calc.max(0pt, ..cells.zip(widths).map(((cell, width)) => {
          let span = span(cell, tracks)
          (width - gutter * (span - 1)) / span
        }))
        if space > 0% { return place((calc.max(natural, base / float(space)),) * tracks) }
        if float(space) * natural >= base { return place((natural,) * tracks) }
        if tracks == required { return place((calc.max(natural, minimum.length),) * tracks) }
      }
    })
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  tracks
}
