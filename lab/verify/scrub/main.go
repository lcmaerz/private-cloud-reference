// Command scrub runs the redaction patterns over the corpus with the regex engine Alloy uses
// (Go regexp, RE2) and the semantics of loki.process stage.replace: for every match, the capture
// group is replaced, the rest of the match stays; patterns run in order, each on the previous
// output. Card regex-corpus (T6); driven by lab/verify/regex-corpus-check.sh.
//
//	go run . <patterns.json> <corpus.json>
//
// Prints one tab-separated line per check: name, expected, actual. Stdlib only.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strings"
)

type pattern struct {
	Name       string `json:"name"`
	Class      string `json:"class"`
	Expression string `json:"expression"`
	Replace    string `json:"replace"`
	re         *regexp.Regexp
}

type corpus struct {
	Positive []struct {
		In  string `json:"in"`
		Out string `json:"out"`
	} `json:"positive"`
	Negative []string `json:"negative"`
}

func load(path string, v any) {
	b, err := os.ReadFile(path)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	if err := json.Unmarshal(b, v); err != nil {
		fmt.Fprintln(os.Stderr, path+":", err)
		os.Exit(2)
	}
}

// replaceGroups is stage.replace: every capture group of every match becomes repl.
func replaceGroups(re *regexp.Regexp, s, repl string) (string, int) {
	var b strings.Builder
	last, hits := 0, 0
	for _, m := range re.FindAllStringSubmatchIndex(s, -1) {
		for g := 1; 2*g < len(m); g++ {
			if m[2*g] < 0 {
				continue
			}
			b.WriteString(s[last:m[2*g]])
			b.WriteString(repl)
			last = m[2*g+1]
			hits++
		}
	}
	b.WriteString(s[last:])
	return b.String(), hits
}

func emit(name, want, got string) { fmt.Printf("%s\t%s\t%s\n", name, want, got) }

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: scrub <patterns.json> <corpus.json>")
		os.Exit(2)
	}
	var p struct {
		Patterns []*pattern `json:"patterns"`
	}
	var c corpus
	load(os.Args[1], &p)
	load(os.Args[2], &c)

	for _, pt := range p.Patterns {
		re, err := regexp.Compile(pt.Expression)
		if err != nil {
			emit("pattern."+pt.Name+".compiles_re2", "yes", "no ("+err.Error()+")")
			continue
		}
		pt.re = re
		emit("pattern."+pt.Name+".compiles_re2", "yes", "yes")
		emit("pattern."+pt.Name+".one_capture_group", "1", fmt.Sprint(re.NumSubexp()))
	}
	hits := map[string]int{}
	run := func(s string) string {
		for _, pt := range p.Patterns {
			if pt.re == nil {
				continue
			}
			var n int
			s, n = replaceGroups(pt.re, s, pt.Replace)
			hits[pt.Name] += n
		}
		return s
	}
	for i, t := range c.Positive {
		got := run(t.In)
		emit(fmt.Sprintf("positive.%02d", i+1), t.Out, got)
		// Redacted output must be stable: a replacement token never triggers a pattern.
		emit(fmt.Sprintf("positive.%02d.stable", i+1), got, run(got))
	}
	for _, pt := range p.Patterns {
		emit("pattern."+pt.Name+".used_by_positive_corpus", "yes", map[bool]string{true: "yes", false: "no"}[hits[pt.Name] > 0])
	}
	for i, t := range c.Negative {
		emit(fmt.Sprintf("negative.%02d", i+1), t, run(t))
	}
}
