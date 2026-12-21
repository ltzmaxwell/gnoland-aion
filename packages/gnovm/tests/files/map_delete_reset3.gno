package main

func main() {
	m := map[string]int{"a": 1, "b": 2, "c": 3, "d": 4, "e": 5}
	s := ""
	for k := range m {
		if m[k] == 6 {
			continue // added during range: may or may not be produced
		}
		s += k
		if k == "a" {
			delete(m, "c")
			delete(m, "a")
		}
		if k == "b" {
			m["a"] = 6
			delete(m, "b")
		}
	}
	println(s, len(m))
	s = ""
	for k, v := range m {
		s += k + string(rune('0'+v))
	}
	println(s)
}

// Output:
// abde 3
// d4e5a6
