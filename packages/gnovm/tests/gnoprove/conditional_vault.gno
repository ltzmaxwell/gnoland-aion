// PKGPATH: gno.land/r/demo/conditional_vault
package conditional_vault

// Correct only if callers honour `@requires`, which nothing checks at call time:
// gnoprove reports "conditional", not "proven".
// @requires bal >= 0
// @requires amt >= 0
// @requires bal >= amt
// @ensures result >= 0
func SafeWithdraw(bal int, amt int) int {
	return bal - amt
}

func main() {
	println(SafeWithdraw(10, 50))
}

// Output:
// -40
