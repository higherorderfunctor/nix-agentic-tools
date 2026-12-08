// cspell:ignore fset
// Copied into a copy of cmd/mcp-grafana by lib/extracted's goTestExtract; it
// is not part of mcp-grafana. In-package, so it reads the files the platform
// builds. The output comes from lib/extracted/go/nat_shared_test.go.
//
// TestNatExtract writes cli.flags to $NAT_EXTRACT_OUT: one node per flag
// registered on the default set. Facts use dots as path separators, so keys
// replace dots with hyphens. Each record keeps the exact --name for argv,
// its kind, the default as the source spells it, and the usage string.
//
// Go's type checker reads the package, so a usage built from this package's
// constants or an imported package's is recorded as its value, where --help
// prints the source text. A registration the walk cannot read is refused,
// never skipped: a skipped one would leave the typed settings silently short
// of a flag. The smallest source of each shape runs through the same two
// steps first, so each refusal is shown to fire.
package main

import (
	"flag"
	"fmt"
	"go/ast"
	"go/build"
	"go/constant"
	"go/importer"
	"go/parser"
	"go/token"
	"go/types"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// One flag of the default set, including its original argv spelling.
type flagRegistration struct {
	Default string `json:"default"`
	Kind    string `json:"kind"`
	Name    string `json:"name"`
	Usage   string `json:"usage"`
}

// flagFactKey keeps the argv spelling in one segment of a facts path.
func flagFactKey(argvName string) string {
	return strings.ReplaceAll(argvName, ".", "-")
}

// The fact type of each function of package flag that registers a flag. Its
// Var twin, which takes the target first, has the same type.
var flagKinds = map[string]string{
	"Bool":     "bool",
	"Duration": "duration",
	"Float64":  "number",
	"Int":      "int",
	"Int64":    "int",
	"String":   "string",
}

// The functions of package flag this release calls that register nothing.
var flagReaders = map[string]bool{"Parse": true, "Visit": true}

// A file of the checked package with its text, so a default is read as
// written.
type checkedFile struct {
	*ast.File
	text []byte
}

// Checks the package in `dir` from source: the files the platform builds, each
// import resolved by the source importer, which finds a dependency through
// `go list` (taking `-mod=vendor` from the environment) and the standard
// library in place. Every error is collected, none skipped.
func checkPackage(fset *token.FileSet, dir string) ([]checkedFile, *types.Info, []string) {
	bp, err := build.ImportDir(dir, 0)
	if err != nil {
		return nil, nil, []string{err.Error()}
	}
	info := &types.Info{
		Selections: map[*ast.SelectorExpr]*types.Selection{},
		Types:      map[ast.Expr]types.TypeAndValue{},
		Uses:       map[*ast.Ident]types.Object{},
	}
	var failures []string
	for _, name := range bp.IgnoredGoFiles {
		if !strings.HasSuffix(name, "_test.go") {
			failures = append(failures, name+": build constraints exclude a non-test Go file")
		}
	}
	conf := types.Config{
		Error:    func(err error) { failures = append(failures, err.Error()) },
		Importer: importer.ForCompiler(fset, "source", nil),
	}
	var files []checkedFile
	var syntax []*ast.File
	for _, name := range bp.GoFiles {
		text, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			failures = append(failures, err.Error())
			continue
		}
		file, err := parser.ParseFile(fset, name, text, parser.SkipObjectResolution)
		if err != nil {
			failures = append(failures, err.Error())
			continue
		}
		files = append(files, checkedFile{file, text})
		syntax = append(syntax, file)
	}
	_, _ = conf.Check(bp.ImportPath, fset, syntax, info)
	return files, info, failures
}

// Whether `fn` is a function or a method package flag declares.
func declaredInFlag(fn *types.Func) bool {
	return fn.Pkg() != nil && fn.Pkg().Path() == "flag"
}

// The string constant `expr` evaluates to; false when it is not one.
func stringConstant(expr ast.Expr, info *types.Info) (string, bool) {
	value := info.Types[expr].Value
	if value == nil || value.Kind() != constant.String {
		return "", false
	}
	return constant.StringVal(value), true
}

// Reads every call into package flag in the checked `files`. A registering
// function names its flag, its default and its usage in its last three
// arguments, so its Var twin's leading target needs no case of its own.
// Returns the flags by name and every reason the package cannot be read, each
// naming file and line.
func flagRegistrations(fset *token.FileSet, files []checkedFile, info *types.Info) (map[string]flagRegistration, []string) {
	flags := map[string]flagRegistration{}
	// The identifiers that call a function package flag declares.
	called := map[*ast.Ident]bool{}
	var refusals []string
	refuse := func(node ast.Node, message string) {
		position := fset.Position(node.Pos())
		refusals = append(refusals, fmt.Sprintf("%s:%d: %s", position.Filename, position.Line, message))
	}
	for _, file := range files {
		ast.Inspect(file.File, func(node ast.Node) bool {
			call, isCall := node.(*ast.CallExpr)
			if !isCall {
				return true
			}
			selector, isSelector := call.Fun.(*ast.SelectorExpr)
			if !isSelector {
				return true
			}
			fn, isFunction := info.Uses[selector.Sel].(*types.Func)
			if !isFunction || !declaredInFlag(fn) {
				return true
			}
			called[selector.Sel] = true
			if info.Selections[selector] != nil {
				refuse(call, "methods declared by package flag are not supported")
				return true
			}
			kind, registers := flagKinds[strings.TrimSuffix(fn.Name(), "Var")]
			if !registers {
				if !flagReaders[fn.Name()] {
					refuse(call, "flag."+fn.Name()+" is not a registration this extractor reads")
				}
				return true
			}
			nameArg, defaultArg, usageArg := call.Args[len(call.Args)-3], call.Args[len(call.Args)-2], call.Args[len(call.Args)-1]
			name, isString := stringConstant(nameArg, info)
			if !isString {
				refuse(nameArg, "the name of a flag registered here is not a string constant")
				return true
			}
			argvName := "--" + name
			usage, isString := stringConstant(usageArg, info)
			if !isString {
				refuse(usageArg, "the usage of "+argvName+" is not a string constant")
				return true
			}
			key := flagFactKey(argvName)
			if previous, seen := flags[key]; seen {
				refuse(call, argvName+" and "+previous.Name+" share the fact key "+key)
				return true
			}
			start, end := fset.Position(defaultArg.Pos()), fset.Position(defaultArg.End())
			flags[key] = flagRegistration{Default: string(file.text[start.Offset:end.Offset]), Kind: kind, Name: argvName, Usage: usage}
			return true
		})
	}
	// The walk resolves qualified calls even through an import alias. Using
	// a function as a value or through a dot import can hide a registration.
	for id, object := range info.Uses {
		if fn, isFunction := object.(*types.Func); isFunction && declaredInFlag(fn) && !called[id] {
			refuse(id, "flag."+fn.Name()+" is used outside a call into package flag")
		}
	}
	slices.Sort(refusals)
	return flags, refusals
}

// The source of each shape is the body of one function in a package whose only
// import is flag; its first statement is on line 6.
const shapeWrapper = `package main

import "flag"

func register() {
%s
}
`

// The smallest source that shows each shape the extractor must read or
// refuse, with what it must make of it.
var shapes = []struct {
	name        string
	source      string
	ignoredFile string
	flags       map[string]flagRegistration
	refusals    []string
	failures    []string
}{{
	name: "constants resolve and the default stays as written",
	source: `const usage = "Serve "
flag.BoolVar(new(bool), "on", false, usage+"requests")
flag.Int64("bytes", 100<<30, "a number of bytes")
flag.String("server.addr", ":8080"+usage, "the address")`,
	flags: map[string]flagRegistration{
		"--bytes":       {Default: "100<<30", Kind: "int", Name: "--bytes", Usage: "a number of bytes"},
		"--on":          {Default: "false", Kind: "bool", Name: "--on", Usage: "Serve requests"},
		"--server-addr": {Default: `":8080"+usage`, Kind: "string", Name: "--server.addr", Usage: "the address"},
	},
}, {
	name:     "a call into package flag that registers a custom value",
	source:   `flag.Var(nil, "on", "a custom Value")`,
	refusals: []string{"case.go:6: flag.Var is not a registration this extractor reads"},
}, {
	name: "a method call on a private flag set",
	source: `fs := &flag.FlagSet{}
fs.String("on", "", "usage")`,
	refusals: []string{"case.go:7: methods declared by package flag are not supported"},
}, {
	name: "a name or usage that is not a string constant",
	source: `name, usage := "on", "switch"
flag.Bool(name, false, "a constant usage")
flag.Bool("later", false, usage)`,
	refusals: []string{
		"case.go:7: the name of a flag registered here is not a string constant",
		"case.go:8: the usage of --later is not a string constant",
	},
}, {
	name: "a name registered twice",
	source: `flag.Bool("on", false, "first")
flag.Bool("on", false, "second")`,
	flags:    map[string]flagRegistration{"--on": {Default: "false", Kind: "bool", Name: "--on", Usage: "first"}},
	refusals: []string{"case.go:7: --on and --on share the fact key --on"},
}, {
	name: "a flag function used as a value",
	source: `add := flag.String
add("on", "", "usage")`,
	refusals: []string{"case.go:6: flag.String is used outside a call into package flag"},
}, {
	name:        "a build constraint excludes a non-test file",
	source:      `flag.Bool("on", false, "usage")`,
	ignoredFile: "//go:build ignore\n\npackage main\n",
	failures:    []string{"ignored.go: build constraints exclude a non-test Go file"},
}}

// Runs each shape through the same two steps as the real package and holds it
// to its flags and its refusals.
func checkShapes(t *testing.T) {
	t.Helper()
	for _, shape := range shapes {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "case.go"), []byte(fmt.Sprintf(shapeWrapper, shape.source)), 0o644); err != nil {
			t.Fatal(err)
		}
		if shape.ignoredFile != "" {
			if err := os.WriteFile(filepath.Join(dir, "ignored.go"), []byte(shape.ignoredFile), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		fset := token.NewFileSet()
		files, info, failures := checkPackage(fset, dir)
		if !slices.Equal(failures, shape.failures) {
			t.Errorf("%s: package failures %q, want %q", shape.name, failures, shape.failures)
		}
		if len(failures) > 0 || len(shape.failures) > 0 {
			continue
		}
		flags, refusals := flagRegistrations(fset, files, info)
		if !slices.Equal(refusals, shape.refusals) || !maps.Equal(flags, shape.flags) {
			t.Errorf("%s:\n\trefusals %q, want %q\n\tflags %v, want %v", shape.name, refusals, shape.refusals, flags, shape.flags)
		}
	}
}

func TestNatExtract(t *testing.T) {
	checkShapes(t)
	fset := token.NewFileSet()
	files, info, failures := checkPackage(fset, ".")
	if len(failures) > 0 {
		t.Fatalf("cannot read cmd/mcp-grafana:\n%s", strings.Join(failures, "\n"))
	}
	flags, refusals := flagRegistrations(fset, files, info)
	if len(refusals) > 0 {
		t.Fatalf("cmd/mcp-grafana registers flags in shapes this extractor cannot read:\n%s", strings.Join(refusals, "\n"))
	}
	// Dependencies have already run their init functions against CommandLine.
	flag.CommandLine.VisitAll(func(f *flag.Flag) {
		argvName := "--" + f.Name
		if !strings.HasPrefix(f.Name, "test.") && flags[flagFactKey(argvName)].Name != argvName {
			t.Errorf("flag %s is registered at init but missing from extraction", argvName)
		}
	})
	if t.Failed() {
		return
	}
	natWrite(t, map[string]any{"cli": map[string]any{"flags": flags}})
}
