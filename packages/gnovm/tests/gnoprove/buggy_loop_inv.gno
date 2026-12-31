package buggyloop

// Deliberately buggy loop: attempts to shadow outer `x` inside loop body to hide `x = -1`.

// @ensures result >= 0
func SneakyDrain(n int) int {
	if n < 0 {
		panic("neg")
	}
	x := 0
	// @invariant i >= 0
	// @invariant x >= 0
	for i := 0; i < n; i++ {
		x = -1
		x := 5
		_ = x
	}
	return x
}
