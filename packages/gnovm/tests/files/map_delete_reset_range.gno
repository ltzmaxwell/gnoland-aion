package main

func mk() map[string]int {
	return map[string]int{"a": 1, "b": 2, "c": 3, "d": 4}
}

func keys(m map[string]int) string {
	s := ""
	for k := range m {
		s += k
	}
	return "[" + s + "]"
}

func main() {
	m := mk()
	s := ""
	for k := range m {
		s += k
		delete(m, k)
	}
	println("current", s, len(m), keys(m))

	m = mk()
	s = ""
	for k := range m {
		s += k
		if k == "a" {
			delete(m, "c")
		}
	}
	println("later", s, len(m), keys(m))

	m = mk()
	s = ""
	for k := range m {
		s += k
		if k == "c" {
			delete(m, "a")
		}
	}
	println("earlier", s, len(m), keys(m))

	m = mk()
	s = ""
	for k := range m {
		s += k
		for _, x := range []string{"a", "b", "c", "d"} {
			delete(m, x)
		}
	}
	println("all", s, len(m), keys(m))

	m = mk()
	s = ""
	for k := range m {
		if m[k] == 9 {
			continue // re-added during range: may or may not be produced
		}
		s += k
		if k == "b" {
			delete(m, "b")
			m["b"] = 9
		}
	}
	println("reset", s, len(m), keys(m), m["b"])

	m = mk()
	n := 0
	for k := range m {
		n++
		delete(m, k)
		m[k] = 5
		if n >= 100 {
			break
		}
	}
	println("spin", n < 100, len(m), keys(m))
}

// Output:
// current abcd 0 []
// later abd 3 [abd]
// earlier abcd 3 [bcd]
// all a 0 []
// reset abcd 4 [acdb] 9
// spin true 4 [abcd]
