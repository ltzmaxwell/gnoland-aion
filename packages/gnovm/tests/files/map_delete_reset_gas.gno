package main

// Pins the gas of a set after a delete: the key list is rebuilt, charging one per listed key.
func main() {
	m := map[string]int{}
	m["a"] = 1
	m["b"] = 2
	m["c"] = 3
	delete(m, "b")
	m["d"] = 4
	m["b"] = 5
	println(len(m))
}

// Output:
// 4

// Gas:
// 213
