#let flow(
  items,
  render: item => item,
  height: auto,
  columns: 2,
  minimum: 1em,
  gap: 0pt,
  gutter: 1em,
  penalty: (left, right) => 0,
) = context {
  if items.len() == 0 { return }
  let bodies = items.map(render)
  let cuts = ((0, 0),) + items.windows(2).enumerate(start: 1)
    .map(((index, (left, right))) => (index, penalty(left, right)))
    .filter(cut => cut.last() != none) + ((items.len(), 0),)
  let groups = cuts.windows(2).map(((first, last)) => (first.first(), last.first()))
  let columns = calc.clamp(columns, 1, groups.len())
  let gutter = calc.max(0pt, gutter.to-absolute())
  let gap = calc.max(0pt, gap.to-absolute())
  let minimum = minimum + 0pt + 0%
  let relative(value, base) = value.length.to-absolute() + value.ratio * base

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
    let body = html.elem("div", attrs: (style: style, dir: direction()), groups.map(((start, end)) =>
      html.elem("div", attrs: (style: "break-inside:avoid-column"), records.slice(start, end).join()),
    ).join())
    return html.elem("div", attrs: (style: "container-type:inline-size"), body)
  }

  layout(size => {
    let intrinsic = size.width.pt().is-infinite()
    let fit(step) = if step > 0pt { calc.floor(calc.min(columns, (size.width + gutter) / step)) } else { columns }
    let count = if intrinsic { columns } else { calc.max(1, fit(calc.max(0pt, relative(minimum, size.width)) + gutter)) }
    let width = if intrinsic { calc.max(minimum.length.to-absolute(), ..bodies.map(body => measure(body).width)) }
    else { (size.width - gutter * (count - 1)) / count }
    let record = block.with(width: width, spacing: 0pt, inset: 0pt)
    let blocks = bodies.map(record)
    let offsets = (0pt,)
    for (first, last) in groups {
      let extent = blocks.slice(first, last).map(body => measure(body).height + gap).sum()
      offsets.push(offsets.last() + extent)
    }
    let extent(start, end) = calc.max(0pt, offsets.at(end) - offsets.at(start) - gap)
    let capacity = calc.min(size.height, extent(0, groups.len()))
    let capacity = if height == auto { capacity } else {
      let height = height + 0pt + 0%
      let base = if size.height.pt().is-infinite() { capacity } else { size.height }
      calc.max(0pt, calc.min(relative(height, base), capacity))
    }

    let partition(first, last, limit) = {
      let plans = ((0, 0, -first),)
      for end in range(first + 1, last + 1) {
        let score(start, size) = {
          let (segments, cost, _) = plans.at(start - first)
          let slack = if limit > 0pt { calc.max(0pt, limit - size) / limit } else { 0 }
          (segments + 1, cost + cuts.at(start).last() + slack * slack, -start)
        }
        let whole = extent(first, end)
        let best = if whole <= limit { score(first, whole) } else {
          let start = end - 1
          let best = score(start, extent(start, end))
          while start > first {
            start -= 1
            let size = extent(start, end)
            if size > limit { break }
            best = calc.min(best, score(start, size))
          }
          best
        }
        plans.push(best)
      }
      let end = last
      let segments = while end > first {
        let start = -plans.at(end - first).last()
        let segment = (start, end)
        end = start
        (segment,)
      }
      segments.rev()
    }

    let balance(first, last) = {
      if count >= last - first {
        return calc.max(..range(first, last).map(index => extent(index, index + 1)))
      }
      let ends = range(first, last + 1)
      let costs = ends.map(end => extent(first, end))
      for _ in range(1, count) {
        let split = first
        let prefix(end) = costs.at(end - first)
        costs = for end in ends {
          while split < end and prefix(split) < extent(split, end) { split += 1 }
          let cost(start) = calc.max(prefix(start), extent(start, end))
          (calc.min(cost(split), cost(calc.max(first, split - 1))),)
        }
      }
      costs.last()
    }

    let body-at((start, end), entries) = entries.slice(cuts.at(start).first(), cuts.at(end).first())
    let packed = for (start, end) in partition(0, groups.len(), capacity) {
      if extent(start, end) > capacity { (none, (start, end), none) }
      else { ((start, end),) }
    }
    let rows = for run in packed.split(none) { run.chunks(count) }
    rows.map(row => {
      let first = row.first().first()
      let last = row.last().last()
      if extent(first, first + 1) > capacity {
        let wide = block.with(width: width * count + gutter * (count - 1), spacing: 0pt, inset: 0pt)
        let contents = stack(dir: ttb, spacing: gap, ..body-at((first, last), bodies).map(wide))
        wide(breakable: measure(contents).height > size.height, contents)
      } else {
        let segments = if height == auto and count > 1 { partition(first, last, balance(first, last)) } else { row }
        let contents = segments.map(segment => stack(dir: ttb, spacing: gap, ..body-at(segment, blocks)))
        block(spacing: 0pt, inset: 0pt, breakable: false,
          grid(columns: (width,) * count, column-gutter: gutter, inset: 0pt, align: top + start, ..contents),
        )
      }
    }).join(v(gap, weak: true))
  })
}
