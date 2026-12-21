package main

func main() {
	m := map[string]int{}
	m["a"] = 1
	m["b"] = 2
	m["c"] = 3
	delete(m, "b")
	m["b"] = 7
	n := 0
	s := ""
	for k, v := range m {
		s += k + "=" + itoa(v) + ";"
		n++
	}
	println(s, n, len(m))
}

func itoa(v int) string {
	if v < 10 {
		return string(rune('0' + v))
	}
	return "?"
}

// Output:
// a=1;c=3;b=7; 3 3
