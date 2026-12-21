package main

import "net/url"

func main() {
	v := url.Values{}
	v.Set("a", "1")
	v.Set("b", "2")
	v.Set("c", "3")
	v.Del("b")
	v.Set("b", "7")
	s := ""
	n := 0
	for k := range v {
		s += k
		n++
	}
	println(s, n, len(v), v.Encode())
	v.Del("c")
	v.Del("zz")
	v.Add("c", "4")
	v.Add("c", "5")
	println(len(v), v.Encode())
}

// Output:
// acb 3 3 a=1&b=7&c=3
// 3 a=1&b=7&c=4&c=5
