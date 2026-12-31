#let (fit-variant, fit-text) = {

  // --- [OPERATIONS] --------------------------------------------------------------------

  let finite(length) = not length.pt().is-infinite()

  let resolve(value, base) = {
    let relative = value + 0pt + 0%
    let length = relative.length.to-absolute()
    if finite(base) { length + relative.ratio * base } else { length }
  }

  let select(count, candidate, fallback, width, height, wrap) = layout(available => {
    let limit(requested, capacity) = {
      if requested == auto { capacity }
      else { calc.min(calc.max(0pt, resolve(requested, capacity)), capacity) }
    }
    let width = limit(width, available.width)
    let height = limit(height, available.height)
    let intrinsic = not (finite(width) or finite(height))
    let measure-width = if wrap and finite(width) and width > 0pt { width } else { auto }
    let measure-height = if finite(available.height) and height < available.height { available.height } else { auto }
    let within-width(body) = if width < available.width and body != none {
      block(width: width, spacing: 0pt, body)
    } else {
      body
    }

    for index in range(count) {
      let body = candidate(index)
      if intrinsic or {
        let size = measure(width: measure-width, height: measure-height, body)
        size.width <= width and size.height <= height
      } {
        return within-width(body)
      }
    }
    within-width(fallback())
  })

  let fit-variant(
    variants,
    width: auto,
    height: auto,
    wrap: false,
    overflow: auto,
    html: auto,
  ) = context {
    let fallback() = if overflow == auto { variants.last(default: none) } else { overflow }
    if target() == "paged" {
      let count = if overflow == auto { calc.max(0, variants.len() - 1) } else { variants.len() }
      select(count, index => variants.at(index), fallback, width, height, wrap)
    } else if html == auto {
      variants.first(default: fallback())
    } else {
      html
    }
  }

  let fit-text(
    body,
    min: 0.75em,
    max: 1em,
    samples: 17,
    width: auto,
    height: auto,
    wrap: false,
    overflow: auto,
    html: auto,
  ) = context {
    let render(size) = if type(body) == function { body(size) } else { text(size: size, body) }
    let absolute(size) = resolve(size, (1em).to-absolute())
    if target() == "paged" {
      let upper = absolute(max)
      let lower = calc.min(upper, absolute(min))
      let intervals = calc.max(samples, 2) - 1
      let count = if lower == upper { calc.clamp(samples, 0, 1) } else { calc.max(0, samples) }
      let probes = if count > 0 and overflow == auto and (lower == upper or count > 1) { count - 1 } else { count }
      let candidate(index) = {
        let fraction = index / intervals
        render((1 - fraction) * upper + fraction * lower)
      }
      let fallback() = if overflow == auto { render(lower) } else { overflow }
      select(probes, candidate, fallback, width, height, wrap)
    } else if html == auto {
      if type(body) == function { render(absolute(max)) } else { body }
    } else {
      html
    }
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  (fit-variant, fit-text)
}
