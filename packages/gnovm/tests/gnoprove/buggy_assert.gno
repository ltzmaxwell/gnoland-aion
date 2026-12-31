package buggyassert

// Deliberately buggy mid-function assertion.

// @ensures result >= 0
func BadAssert(x int) int {
	if x < 0 {
		panic("neg")
	}
	// @assert x >= 10
	return x
}
