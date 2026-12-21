// PKGPATH: gno.land/r/demo/verified_vault
package verified_vault

// @ensures result >= 0
// @ensures result == bal - amt
func SafeWithdraw(bal int, amt int) int {
	if amt < 0 || amt > bal {
		panic("amount exceeds balance")
	}
	return bal - amt
}

// @ensures result >= lo
// @ensures result <= hi
func Clamp(x int, lo int, hi int) int {
	if lo > hi {
		panic("empty range")
	}
	if x < lo {
		return lo
	}
	if x > hi {
		return hi
	}
	return x
}

func main() {
	println("withdraw:", SafeWithdraw(100, 30))
	println("clamp:", Clamp(250, 0, 100))
}

// Output:
// withdraw: 70
// clamp: 100
