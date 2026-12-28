internal import Fixtures

// --- [FIXTURES] ------------------------------------------------------------------------

extension Raster<Bool> {
    var signedDistances: Raster<Float> {
        Raster<Float>(width: width, height: height) { x, y in
            let squares = values.indices.lazy.filter { other in values[other] != self[x, y] }.map { other in
                let (row, column) = other.quotientAndRemainder(dividingBy: width)
                return (x - column) * (x - column) + (y - row) * (y - row)
            }
            return (self[x, y] ? -1 : 1) * Float(squares.min() ?? (width * width + height * height)).squareRoot()
        }
    }
}
