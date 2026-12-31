package govquorum

// Verified governance quorum evaluator & bounded epoch counter (gnoprove v2).

// @ensures result >= 0
// @ensures result <= 2
func EvalQuorum(yesVotes int, noVotes int, quorum int) int {
	switch {
	case yesVotes < 0 || noVotes < 0 || quorum <= 0:
		panic("invalid tally inputs")
	case yesVotes >= quorum && yesVotes > noVotes:
		return 2
	case noVotes >= quorum:
		return 1
	default:
		return 0
	}
}

// @ensures result == epochs
// @ensures result >= 0
func CountEpochs(epochs int) int {
	if epochs < 0 {
		panic("negative epochs")
	}
	done := 0
	// @invariant i >= 0
	// @invariant i <= epochs
	// @invariant done == i
	for i := 0; i < epochs; i++ {
		done = done + 1
	}
	// @assert done == epochs
	return done
}

func Render(path string) string {
	return "# Verified Governance Quorum\n\nQuorum state machine and epoch counter verified by **gnoprove v2**."
}
