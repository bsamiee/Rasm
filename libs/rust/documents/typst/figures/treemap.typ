#let (treemap-layout, treemap) = {

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [GEOMETRY]

  let absolute(value) = if value.em == 0em { value.abs } else { value.to-absolute() }
  let visible(bounds) = bounds != none and bounds.width > 0pt and bounds.height > 0pt
  let no-inset(_) = (:)

  let resolve(value, size) = {
    let relative = value + 0pt + 0%
    absolute(relative.length) + relative.ratio * size
  }

  // --- [LAYOUT]

  let hierarchy(records, weight, children) = {
    let descend(records, parent) = records.enumerate().map(((index, record)) => {
      let path = parent + (index,)
      let nested = children(record)
      let branches = if nested != none { descend(nested, path) } else { () }
      let mass = if branches.len() > 0 { branches.map(node => node.weight).sum() }
      else {
        let amount = float(weight(record))
        if amount.is-infinite() or amount.is-nan() { 0.0 } else { calc.max(0.0, amount) }
      }
      (record: record, path: path, weight: mass, bounds: none, children: branches)
    })
    descend(records, ())
  }

  let squarify(nodes, bounds, ratio) = {
    let positions = nodes.map(_ => none)
    if not visible(bounds) { return positions }
    let ordered = nodes.enumerate().filter(((_, node)) => node.weight > 0)
      .sorted(key: ((_, node)) => -node.weight)
    let count = ordered.len()
    if count == 0 { return positions }
    let scale = ordered.first().last().weight
    let weights = ordered.map(((_, node)) => node.weight / scale)
    let sums = weights + (0.0,)
    for index in range(count).rev() {
      sums.at(index) += sums.at(index + 1)
    }
    let (x, y, width, height) = bounds
    let start = 0
    while start < count and sums.at(start) > 0.0 and width > 0pt and height > 0pt {
      let wide = width >= height
      let (length, span) = if wide { (width, height) } else { (height, width) }
      let available = sums.at(start)
      let largest = weights.at(start)
      let score(sum, smallest) = {
        let strip = (sum / available) * (length / span)
        if strip == 0.0 or smallest / sum == 0.0 { calc.inf }
        else { calc.max((strip / ratio) / (smallest / sum), (largest / sum) / strip * ratio) }
      }
      let end = start + 1
      let sum = largest
      let worst = score(sum, largest)
      while end < count {
        let next = weights.at(end)
        let candidate = score(sum + next, next)
        if candidate > worst { break }
        sum += next
        worst = candidate
        end += 1
      }
      let strip = if end == count { length } else { length * calc.min(1.0, sum / available) }
      let offset = 0pt
      for index in range(start, end) {
        let stop = if index + 1 == end { span }
        else { calc.min(span, offset + span * (weights.at(index) / sum)) }
        let extent = stop - offset
        let (index, _) = ordered.at(index)
        positions.at(index) = if wide {
          (x: x, y: y + offset, width: strip, height: extent)
        } else {
          (x: x + offset, y: y, width: extent, height: strip)
        }
        offset = stop
      }
      if wide {
        x += strip
        width -= strip
      } else {
        y += strip
        height -= strip
      }
      start = end
    }
    positions
  }

  let partition(nodes, bounds, ratio, inset) = {
    let ratio = calc.max(1.0, ratio)
    let interior(tile) = {
      let specified = inset(tile)
      let axis(size, first, last) = {
        let edge(side, room) = calc.min(room, calc.max(0pt, resolve(specified.at(side, default: 0pt), size)))
        let leading = edge(first, size)
        let trailing = edge(last, size - leading)
        (leading, size - leading - trailing)
      }
      let (x, y, width, height) = tile.bounds
      let (dx, w) = axis(width, "left", "right")
      let (dy, h) = axis(height, "top", "bottom")
      (x: x + dx, y: y + dy, width: w, height: h)
    }
    let descend(nodes, bounds) = nodes.zip(squarify(nodes, bounds, ratio)).map(((node, bounds)) => {
      let tile = node + (bounds: bounds,)
      if visible(bounds) and node.children.len() > 0 {
        tile + (children: descend(node.children, interior(tile)),)
      } else { tile }
    })
    descend(nodes, (x: 0pt, y: 0pt, width: absolute(bounds.width), height: absolute(bounds.height)))
  }

  let treemap-layout(records, size, weight: it => it, children: _ => (), ratio: 1.0, inset: no-inset) = {
    partition(hierarchy(records, weight, children), size, ratio, inset)
  }

  // --- [RENDERING]

  let treemap(
    records,
    weight: it => it,
    children: _ => (),
    width: 100%,
    height: auto,
    aspect: 1.5,
    ratio: 1.0,
    inset: no-inset,
    paint: _ => (stroke: .5pt,),
    label: _ => none,
    describe: tile => [#tile.path.map(index => str(index + 1)).join(".") · #tile.weight],
  ) = context {
    let nodes = hierarchy(records, weight, children)
    let has-area = nodes.any(tile => tile.weight > 0)
    let canvas(available) = {
      let basis = if available.width.pt().is-infinite() { 30em.to-absolute() } else { available.width }
      let w = if width == auto { basis } else { resolve(width, basis) }
      let basis = if available.height.pt().is-infinite() { w / aspect } else { available.height }
      let h = if height == auto { w / aspect } else { resolve(height, basis) }
      let bounds = (width: calc.max(0pt, w), height: calc.max(0pt, h))
      let draw(nodes) = for tile in nodes {
        if visible(tile.bounds) {
          let (x, y, width, height) = tile.bounds
          place(top + left, dx: x, dy: y, block(
            ..((inset: 0pt, spacing: 0pt) + paint(tile)), width: width, height: height,
            breakable: false, clip: true, label(tile),
          ))
          draw(tile.children)
        }
      }
      let tiles = partition(nodes, bounds, ratio, inset)
      block(..bounds, inset: 0pt, spacing: 0pt, breakable: false, clip: true, draw(tiles))
    }
    if target() == "html" {
      let describe-tree(nodes) = if nodes.len() > 0 {
        html.ul(nodes.map(tile => html.li(describe(tile) + describe-tree(tile.children))).join())
      }
      html.div({
        if has-area {
          html.elem("div", attrs: (aria-hidden: "true", style: "max-width:100%;overflow:auto"), html.frame(layout(canvas)))
        }
        describe-tree(nodes)
      })
    } else if has-area { layout(canvas) }
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  (treemap-layout, treemap)
}
