package vaultloop

// Verified batch vault disbursement & tiered fee schedule (gnoprove v2).

// @ensures result >= 0
// @ensures result <= bal
func BatchDisburse(bal int, count int, each int) int {
	if bal < 0 || count < 0 || each < 0 {
		panic("negative argument")
	}
	rem := bal
	// @assert rem == bal
	// @invariant i >= 0
	// @invariant i <= count
	// @invariant rem >= 0
	// @invariant rem <= bal
	for i := 0; i < count; i++ {
		if rem < each {
			panic("insufficient vault balance")
		}
		rem -= each
	}
	// @assert rem >= 0
	// @assert rem <= bal
	return rem
}

// @ensures result >= 5
// @ensures result <= 50
func TierFeeBps(tier int) int {
	switch tier {
	case 0:
		return 50
	case 1, 2:
		return 25
	default:
		return 5
	}
}

func Render(path string) string {
	return "# Verified Batch Vault\n\nAll disbursement loops and fee tiers are statically verified by **gnoprove v2**."
}
