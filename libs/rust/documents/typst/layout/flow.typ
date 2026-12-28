#let flow(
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
  let groups = cuts.windows(2).map(((first, last)) => (first.first(), last.first()))
  let spans = groups.map(((start, end)) => items.slice(start, end).any(span))
  let columns = calc.clamp(columns, 1, groups.len())
  let gutter = calc.max(0pt, gutter.to-absolute())
  let gap = calc.max(0pt, gap.to-absolute())
  let minimum = minimum + 0pt + 0%

  if target() == "html" {
    import "css.typ": dimension, direction
    let style = (
      "column-count:" + str(columns),
      "column-width:" + dimension(minimum, unit: "cqi"),
      "column-gap:" + dimension(gutter),
    ).join(";")
    let records = bodies.map(body =>
      html.elem("div", attrs: (style: "display:flow-root;margin-block-end:" + dimension(gap)), body)
    )
    let body = html.elem("div", attrs: (style: style, dir: direction()), groups.enumerate().map(((index, (start, end))) => {
      let style = if spans.at(index) { "column-span:all" } else { "break-inside:avoid-column" }
      html.elem("div", attrs: (style: style), records.slice(start, end).join())
    }).join())
    return html.elem("div", attrs: (style: "container-type:inline-size"), body)
  }

  let records = groups.enumerate().map(((index, (start, end))) =>
    arguments(bodies.slice(start, end), spans.at(index), cuts.at(index).last())
  )
  sys.paginate(records, columns, minimum, height, gap, gutter)
}
