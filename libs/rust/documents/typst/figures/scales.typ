#let (finite, scale) = {

  // --- [VALUES] ------------------------------------------------------------------------

  let day = int(duration(days: 1).seconds())
  let minute = int(duration(minutes: 1).seconds())
  let hour = int(duration(hours: 1).seconds())
  let month = 365.2425 * day / 12
  let timed-steps = (1, 5, 10, 15, 30)
  let min-exponent = -323
  let max-safe-integer = calc.pow(2, 53)

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [NUMERICS]

  let finite(value) = value != none and (type(value) != float or not (value.is-nan() or value.is-infinite()))
  let order(value) = calc.max(min-exponent, calc.floor(calc.log(value)))
  let power(exponent) = calc.pow(10.0, float(exponent))
  let step-size(low, high, intervals) = if high - low == float.inf { high / intervals - low / intervals } else { (high - low) / intervals }

  let increment(step, minimum: min-exponent) = {
    let exponent = calc.max(minimum, order(step))
    let ratio = step / power(exponent)
    let factor = if ratio >= calc.sqrt(50) { 10 } else if ratio >= calc.sqrt(10) { 5 } else if ratio >= calc.sqrt(2) { 2 } else { 1 }
    (factor, exponent)
  }

  let nice(step) = {
    let (factor, exponent) = increment(step)
    factor * power(exponent)
  }

  let lattice(low, high, step, clean: value => value) = {
    let first = calc.round(low / step)
    let length = calc.round(high / step) - first + 1
    if finite(length) {
      range(int(calc.max(0, length))).map(index => clean((first + index) * step)).filter(value => low <= value and value <= high).dedup()
    } else { () }
  }

  // --- [TICKS]

  let linear-ticks(low, high, intervals) = {
    let desired = step-size(low, high, intervals)
    let step = if desired > 0 and finite(desired) { nice(desired) }
    if finite(step) { lattice(low, high, step, clean: value => calc.round(value, digits: -order(step))) } else { () }
  }

  let decimal-ticks(low, high, lower, upper, intervals, wide-integer, anchor) = {
    let (factor, exponent) = increment(step-size(lower, upper, intervals), minimum: if wide-integer { 0 } else { -28 })
    if factor * power(exponent) <= calc.max(calc.abs(lower), calc.abs(upper)) {
      let step = factor * calc.pow(decimal(10), exponent)
      let phase = if calc.abs(anchor) < step { anchor } else { calc.rem(anchor, step) }
      let index(value) = (decimal(value) - anchor + phase) / step
      range(calc.ceil(index(low)), calc.floor(index(high)) + 1).map(n => anchor + (n * step - phase))
    } else { () }
  }

  let calendar-ticks(low, high, lower, upper, intervals, dated, quantum, clock, write) = {
    let desired = (upper - lower) / intervals
    let seconds = timed-steps + timed-steps.map(n => n * minute) + (1, 2, 3, 6, 12).map(n => n * hour)
    let fixed = (seconds + if dated { (day, 2 * day, 7 * day, 14 * day) } else { () }).filter(step => step >= quantum).map(step => (step, 0))
    let months = if dated { (1, 2, 3, 6, 12 * int(nice(calc.max(1, desired / (12 * month))))) } else { () }
    let (spacing, months) = (fixed + months.map(n => (n * month, n))).sorted(key: ((step, _)) => calc.abs(calc.log(step / desired))).first()
    let civil(value) = (value.year(), value.month(), value.day())
    let index(value) = value.year() * 12 + value.month() - 1
    let ticks = if months == 0 { lattice(lower, upper, spacing).map(write) } else {
      lattice(index(low), index(high), months).map(value => datetime(
        year: int(calc.div-euclid(value, 12)), month: int(calc.rem-euclid(value, 12)) + 1, day: 1, ..clock,
      ))
    }
    let date = (if low.year() != high.year() { "[year] " } else { "" }) + "[month repr:short]" + if months == 0 { " [day padding:none]" } else { "" }
    let time = "[hour]:[minute]" + if spacing < minute { ":[second]" } else { "" }
    let pattern = if months >= 12 { "[year]" } else if dated and spacing >= day { date } else if dated and civil(low) != civil(high) { date + " " + time } else { time }
    (ticks, pattern)
  }

  let logarithmic-ticks(low, high, lower, upper, intervals, count, base, sign, write) = {
    let powers = lattice(lower, upper, calc.max(1, nice((upper - lower) / intervals))).map(write)
    let subdivisions = if base == 10 and upper - lower <= intervals {
      let (a, b) = (lower * sign, upper * sign).sorted()
      range(calc.floor(a), calc.floor(b) + 1).map(exponent => {
        (1, 2, 5).map(factor => sign * factor * power(exponent))
      }).flatten()
    } else { () }
    let candidates = (if powers.len() >= calc.max(2, count / 2) { powers } else { subdivisions + powers })
      .filter(value => float(low) <= value and value <= float(high)).dedup()
    if candidates.len() >= 2 { candidates } else { linear-ticks(float(low), float(high), intervals) }
  }

  // --- [CONSTRUCTION]

  let build-projection(kind, custom, temporal, logarithmic, exact, epoch, quantum, dated, base, sign, anchor) = {
    if custom { kind } else if temporal {
      (value => (value - epoch).seconds(), value => {
        let seconds = quantum * int(calc.round(value / quantum))
        if dated or (0 <= seconds and seconds < day) { epoch + duration(seconds: seconds) }
      })
    } else if logarithmic {
      (value => {
        let magnitude = sign * float(value)
        if magnitude > 0 { sign * calc.log(magnitude, base: base) }
      }, value => sign * calc.pow(float(base), float(sign * value)))
    } else if exact {
      (value => if type(value) == float or (value < 0) != (anchor < 0) {
        float(value) - float(anchor)
      } else { float(decimal(value) - anchor) }, none)
    } else { (float, value => value) }
  }

  let build-formatter(marks, low, high, temporal, exact, ticks, endpoints, pattern, format) = {
    let gaps = if temporal or exact { () } else {
      marks.filter(finite).windows(2).map(((a, b)) => calc.abs(float(b) - float(a))).filter(gap => gap > 0 and finite(gap))
    }
    let place = if gaps != () { order(calc.min(..gaps)) }
    let magnitude = if not (temporal or exact) { calc.max(calc.abs(float(low)), calc.abs(float(high))) }
    let scientific = magnitude != none and finite(magnitude) and (magnitude < 0.0001 or magnitude >= 1e6)
    value => if type(format) == function { [#format(value)] } else if temporal {
      [#value.display(if format != auto { format } else if endpoints { auto } else { pattern })]
    } else if scientific and finite(value) and value != 0 {
      let number = float(value)
      let exponent = order(calc.abs(number))
      let digits = if place == none { 15 } else { calc.max(0, exponent - place) }
      if digits > 15 { [#str(value)] } else {
        [#str(calc.round(number / power(exponent), digits: digits)) × 10#super(str(exponent))]
      }
    } else { [#str(if place == none or endpoints or ticks != auto { value } else { calc.round(float(value), digits: calc.max(0, -place)) })] }
  }

  let scale(values, extent, domain: auto, count: 5, ticks: auto, kind: auto, base: 10, format: auto) = {
    let logarithmic = kind == "log"
    let custom = type(kind) == array
    let values = values.filter(finite)
    let inferred = if logarithmic {
      let positive = values.filter(value => float(value) > 0)
      if positive != () { positive } else { values.filter(value => float(value) < 0) }
    } else { values }
    let (start, end) = if domain != auto { domain } else if inferred != () {
      (calc.min(..inferred), calc.max(..inferred))
    } else { (if logarithmic { 1 } else { 0 }, if logarithmic { base } else { 1 }) }
    let (low, high) = (start, end).sorted()
    let (origin, limit) = extent
    let intervals = calc.max(2, count) - 1

    let temporal = type(start) == datetime
    let dated = temporal and start.year() != none
    let timed = temporal and start.hour() != none
    let clock = if timed { (hour: 0, minute: 0, second: 0) } else { (:) }
    let epoch = if temporal { datetime(..if dated { (year: 1970, month: 1, day: 5) } else { (:) }, ..clock) }
    let quantum = if dated and not timed { day } else { 1 }

    let sign = if logarithmic and float(low) < 0 { -1 } else { 1 }
    let wide-integer = type(low) == int and type(high) == int and calc.max(calc.abs(float(low)), calc.abs(float(high))) >= max-safe-integer
    let exact = not (custom or logarithmic or temporal) and (wide-integer or decimal in (type(low), type(high)))
    let anchor = if exact and not (low < 0 and high > 0) { decimal(low) } else { decimal(0) }

    let (read, write) = build-projection(kind, custom, temporal, logarithmic, exact, epoch, quantum, dated, base, sign, anchor)
    let project(value) = if finite(value) {
      let number = read(value)
      if finite(number) { float(number) }
    }
    let (first, last) = (project(start), project(end))
    let usable = first != none and last != none
    let (lower, upper) = if usable { (first, last).sorted() } else { (0, 0) }
    let unit = if upper - lower == float.inf { 2 } else { 1 }
    let delta = if usable { last / unit - first / unit } else { 0 }
    let offset = limit - origin
    let interpolate(fraction) = if exact {
      let (start, end) = (decimal(start), decimal(end))
      let weight = decimal(fraction)
      if low < 0 and high > 0 { start * (1 - weight) + end * weight } else { start + (end - start) * weight }
    } else { write((first / unit + delta * fraction) * unit) }

    let (marks, pattern) = if type(ticks) == function { (ticks((start, end), count), auto) }
      else if ticks != auto { (ticks, auto) }
      else if not usable or count < 1 { ((), auto) }
      else if delta == 0 { ((start,), auto) }
      else if count == 1 { ((interpolate(0.5),), auto) }
      else if temporal and not custom { calendar-ticks(low, high, lower, upper, intervals, dated, quantum, clock, write) }
      else if logarithmic { (logarithmic-ticks(low, high, lower, upper, intervals, count, base, sign, write), auto) }
      else if exact { (decimal-ticks(low, high, lower, upper, intervals, wide-integer, anchor), auto) }
      else { (linear-ticks(lower, upper, intervals).map(write), auto) }
    let marks = if ticks == auto { marks.filter(value => value != none and low <= value and value <= high).dedup().sorted() } else { marks }
    let endpoints = ticks == auto and count > 1 and delta != 0 and marks.len() < 2
    let marks = if endpoints { (low, high) } else { marks }
    let marks = if ticks == auto and start > end { marks.rev() } else { marks }

    (
      domain: (start, end),
      map: value => {
        let number = project(value)
        if usable and number != none {
          let fraction = if delta == 0 { 0.5 } else { (number / unit - first / unit) / delta }
          if finite(fraction) { origin + offset * fraction }
        }
      },
      invert: position => if usable {
        if position == origin or delta == 0 or origin == limit { start }
        else if position == limit { end }
        else { interpolate((position - origin) / offset) }
      },
      ticks: marks,
      format: build-formatter(marks, low, high, temporal, exact, ticks, endpoints, pattern, format),
    )
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  (finite, scale)
}
