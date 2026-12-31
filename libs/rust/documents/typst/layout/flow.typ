#let flow = {
  import "css.typ": dimension, direction

  // --- [OPERATIONS] --------------------------------------------------------------------

  let render-html(groups, columns, minimum, gutter, gap) = {
    let style = (
      "column-count:" + str(columns),
      "column-width:" + dimension(minimum, unit: "cqi"),
      "column-gap:" + dimension(gutter),
    ).join(";")
    let record = (style: "display:flow-root;margin-block-end:" + dimension(gap),)
    let body = html.elem("div", attrs: (style: style, dir: direction()), groups.map(group => {
      let style = if group.span { "column-span:all" } else { "break-inside:avoid-column" }
      html.elem("div", attrs: (style: style), group.records.map(body => html.elem("div", attrs: record, body)).join())
    }).join())
    html.elem("div", attrs: (style: "container-type:inline-size"), body)
  }

  let flow(
    items,
    render: item => item,
    height: auto,
    columns: 2,
    minimum: 1em,
    gap: 0pt,
    gutter: 1em,
    penalty: (left, right) => 0,
    span: item => false,
  ) = context {
    if items.len() == 0 { return }
    let bodies = items.map(render)
    let cuts = ((0, 0),) + items.windows(2).enumerate(start: 1)
      .map(((index, (left, right))) => (index, penalty(left, right)))
      .filter(cut => cut.last() != none) + ((items.len(), 0),)
    let groups = cuts.windows(2).map((((start, cost), (end, _))) => (
      records: bodies.slice(start, end),
      span: items.slice(start, end).any(span),
      cost: cost,
    ))
    let columns = calc.clamp(columns, 1, groups.len())
    let gutter = calc.max(0pt, gutter.to-absolute())
    let gap = calc.max(0pt, gap.to-absolute())
    let minimum = minimum + 0pt + 0%

    if target() == "html" {
      return render-html(groups, columns, minimum, gutter, gap)
    }

    let records = groups.map(group => arguments(group.records, group.span, group.cost))
    sys.paginate(records, columns, minimum, height, gap, gutter)
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  flow
}
