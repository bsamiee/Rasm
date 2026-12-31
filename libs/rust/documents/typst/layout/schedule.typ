#let schedule = {

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [CELLS]

  let native(body, kind) = type(body) == content and body.func() == kind
  let items(body) = if type(body) == array { body } else if body == none { () } else { (body,) }

  let format(column, value) = {
    if column.format == none or value == none or native(value, table.cell) { value }
    else { (column.format)(value) }
  }

  let cell(column, body, fill: auto) = {
    if native(body, table.cell) { body }
    else { table.cell(align: column.align, fill: fill, body) }
  }

  let summary-cells(columns, caption, rows) = columns.enumerate().map(((index, column)) => {
    let label = if index == 0 { caption }
    let value = if column.summarize != none { format(column, (column.summarize)(rows)) }
    cell(column, (label, value).filter(item => item != none).join([ ]))
  })

  // --- [RENDERING]

  let group-header(group, column-count, group-level, group-fill) = {
    let specified = group.at("header", default: auto)
    if specified != auto { specified }
    else {
      let title = group.at("title", default: none)
      if title != none {
        table.header(level: group-level, table.cell(colspan: column-count, fill: group-fill, title))
      }
    }
  }

  let schedule(
    groups,
    columns,
    header: auto,
    row: (_, cells) => cells(),
    subtotal: none,
    total: none,
    heading-fill: auto,
    group-fill: auto,
    ..appearance,
  ) = context {
    let columns = columns.map(column => (align: auto, width: auto, format: none, summarize: none) + column)
    let labels = if header == auto {
      (table.header(..columns.map(column => cell(column, column.title, fill: heading-fill))),)
    } else {
      items(header)
    }
    let group-level = 1 + calc.max(0, ..labels.map(item => if native(item, table.header) { item.at("level", default: 1) } else { 0 }))
    let paged = target() == "paged"
    let groups = groups.filter(group => group.rows.len() > 0)
    let active-level = none
    let rows = for group in groups {
      let headings = items(group-header(group, columns.len(), group-level, group-fill))
      let band = if not paged { headings }
      else if headings.len() == 0 and active-level != none {
        let stop = table.header(level: active-level, repeat: false, table.cell(colspan: columns.len(), inset: 0pt, fill: none, stroke: none, []))
        active-level = none
        (stop,)
      } else {
        active-level = headings.fold(active-level, (active, heading) => {
          if native(heading, table.header) {
            let level = heading.at("level", default: 1)
            if active != none and active < level { active }
            else if heading.at("repeat", default: true) { level }
          } else { active }
        })
        headings
      }
      let render = group.at("row", default: row)
      let details = for record in group.rows {
        let cells() = columns.map(column => cell(column, format(column, (column.cell)(record))))
        items(render(record, cells))
      }
      let ending = group.at("subtotal", default: subtotal)
      let summaries = if type(ending) == function { items(ending(group)) }
      else if ending != none { summary-cells(columns, ending, group.rows) } else { () }
      band + details + summaries
    }

    let footer = if type(total) == function { total(groups) }
    else if native(total, table.footer) { total }
    else if total != none {
      table.footer(repeat: false, ..summary-cells(columns, total, groups.map(group => group.rows).join(default: ())))
    }

    table(..appearance.named(), columns: columns.map(column => column.width), ..labels, ..items(rows), ..items(footer))
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  schedule
}
