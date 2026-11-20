// Command dexrs-nav indexes a dex-rs export and answers navigation queries for dexrs.nvim.
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"dexrsnav/internal/index"
	"dexrsnav/internal/server"
)

const usage = `usage: dexrs-nav <command> [options]

commands:
  index  -export DIR [-input APK] [-force]   build (or refresh) the index of an export
  check  -export DIR [-exprs]                validate the maps against the program tables
  serve  -export DIR [-input APK] [-force]   answer JSON-line requests on stdin
  list   -export DIR -kind classes|methods|fields [-filter TEXT] [-limit N]
                                             stream a cached picker list
  query  -export DIR '<json request>'        run one request and print the response
`

func main() {
	if len(os.Args) < 2 {
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	cmd := os.Args[1]
	fs := flag.NewFlagSet(cmd, flag.ExitOnError)
	export := fs.String("export", "", "export root (the directory holding report.json)")
	input := fs.String("input", "", "the APK/DEX the export was made from (default: .dexrs-nvim/input)")
	force := fs.Bool("force", false, "rebuild even when the index is fresh")
	exprs := fs.Bool("exprs", false, "check: also decode code and check expression provenance")
	kind := fs.String("kind", "", "list: classes, methods, or fields")
	filter := fs.String("filter", "", "list: case-insensitive substring of name or descriptor")
	limit := fs.Int("limit", 0, "list: maximum number of matches (0 = no limit)")
	fs.Parse(os.Args[2:])
	if cmd == "help" || cmd == "-h" || cmd == "--help" {
		fmt.Print(usage)
		return
	}
	if *export == "" {
		fmt.Fprintln(os.Stderr, "dexrs-nav: -export is required")
		os.Exit(2)
	}
	progress := func(phase string, done, total int) {
		fmt.Fprintf(os.Stderr, "progress %s %d %d\n", phase, done, total)
	}
	switch cmd {
	case "index":
		t0 := time.Now()
		x, built, err := index.Open(*export, *input, *force, progress)
		if err != nil {
			fail(err)
		}
		out := map[string]any{"built": built, "meta": x.Meta, "elapsed_ms": time.Since(t0).Milliseconds()}
		json.NewEncoder(os.Stdout).Encode(out)
	case "check":
		x, _, err := index.Open(*export, *input, false, progress)
		if err != nil {
			fail(err)
		}
		r, err := x.Check(*exprs)
		if err != nil {
			fail(err)
		}
		e := json.NewEncoder(os.Stdout)
		e.SetIndent("", "  ")
		e.Encode(r)
	case "list":
		if err := list(*export, *kind, *filter, *limit); err != nil {
			fail(err)
		}
	case "serve":
		if err := server.Serve(*export, *input, *force, os.Stdin, os.Stdout); err != nil {
			fail(err)
		}
	case "query":
		x, _, err := index.Open(*export, *input, false, progress)
		if err != nil {
			fail(err)
		}
		s := server.New(x)
		for _, a := range fs.Args() {
			json.NewEncoder(os.Stdout).Encode(s.Handle([]byte(a)))
		}
	default:
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
}

func list(root, kind, filter string, limit int) error {
	if kind != "classes" && kind != "methods" && kind != "fields" {
		return fmt.Errorf("list: invalid kind %q", kind)
	}
	f, err := os.Open(filepath.Join(root, index.Dir, kind+".tsv"))
	if err != nil {
		return err
	}
	defer f.Close()
	if filter == "" && limit <= 0 {
		_, err := io.Copy(os.Stdout, f)
		return err
	}
	out := bufio.NewWriter(os.Stdout)
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 1<<20)
	filter = strings.ToLower(filter)
	count := 0
	for sc.Scan() {
		line := sc.Text()
		fields := strings.SplitN(line, "\t", 7)
		if len(fields) != 7 || (!strings.Contains(strings.ToLower(fields[1]), filter) && !strings.Contains(strings.ToLower(fields[6]), filter)) {
			continue
		}
		if _, err := fmt.Fprintln(out, line); err != nil {
			return err
		}
		count++
		if limit > 0 && count >= limit {
			break
		}
	}
	if err := sc.Err(); err != nil {
		return err
	}
	return out.Flush()
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "dexrs-nav:", err)
	os.Exit(1)
}
