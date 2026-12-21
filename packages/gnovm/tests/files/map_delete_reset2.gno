package main

func show(m map[string]int) {
	s := ""
	n := 0
	for k, v := range m {
		s += k + "=" + string(rune('0'+v)) + ";"
		n++
	}
	println(s, n, len(m))
}

func main() {
	m := map[string]int{}
	m["a"] = 1
	m["b"] = 2
	m["c"] = 3
	delete(m, "b")
	m["b"] = 7
	delete(m, "b")
	m["b"] = 8
	show(m)
	delete(m, "zz")
	delete(m, "a")
	m["a"] = 9
	m["c"] = 4
	show(m)
	delete(m, "c")
	delete(m, "b")
	delete(m, "a")
	show(m)
	m["c"] = 5
	show(m)
}

// Output:
// a=1;c=3;b=8; 3 3
// c=4;b=8;a=9; 3 3
//  0 0
// c=5; 1 1
