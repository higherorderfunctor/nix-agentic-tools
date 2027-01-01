// Joined into the patched sdk/cliproxy/auth package by
// checks/cliproxyapi-key-allowlist.nix. The signature change in
// patches/key-allowlist.patch catches eligibility-constructor callers only.
// See keyAllowlistLoopsWithoutAllows for this scan's scope and limits.
package auth

import (
	"bytes"
	"fmt"
	"go/ast"
	"go/format"
	"go/parser"
	"go/token"
	"go/types"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

// schedulerPicksFilter is why a loop that only feeds the scheduler needs no
// allows call: every scheduler pick builds its predicate with
// scheduledAuthPredicate. Re-check the cited lines on each CPA bump.
const schedulerPicksFilter = "every scheduler pick entry point builds its predicate with scheduledAuthPredicate (patched scheduler.go:493,506,593,602,637 at CPA 8.1.41); re-check on bump"

// Functions that range over the credential pool without an allowlist
// predicate, each with the reason it does not choose a request's credential.
// An entry added here needs that reason, checked against the bump's source.
var keyAllowlistLoopExemptions = map[string]string{
	"Manager.AvailableProviders":                       "lists provider names, chooses no credential",
	"Manager.ForceRefreshAll":                          "refreshes tokens for every credential, serves no request",
	"Manager.HasProviderAuth":                          "reports whether a provider has any credential, chooses none",
	"Manager.IDsByProvider":                            "returns IDs for background Copilot catalog refresh, chooses no request credential",
	"Manager.List":                                     "returns copies of the pool; a caller that selects from them is outside this check",
	"Manager.LookupSessionAffinity":                    "observes a binding for the plugin host's affinity callback; the instance module refuses plugins beside the allowlist",
	"Manager.RefreshSchedulerAll":                      "re-syncs scheduler entries; " + schedulerPicksFilter,
	"Manager.RegisterExecutorWithRevision":             "reschedules refreshes for an executor's credentials",
	"Manager.RestoreCooldownStates":                    "snapshots credential versions for cooldown restoration at startup and reload; scheduler picks still filter",
	"Manager.clearDisabledCooldownStates":              "clears cooldown state on config reload",
	"Manager.cooldownStateRecordsSnapshot":             "snapshots cooldown state for persistence",
	"Manager.publishOAuthModelAliasAndReconcileStates": "publishes the OAuth alias table and reconciles model states into scheduler shards; " + schedulerPicksFilter,
	"Manager.rebuildAPIKeyModelAliasLocked":            "rebuilds model alias tables on config reload",
	"Manager.requestRetryRoundExclusions":              "returns IDs to exclude; it only narrows a selection that still runs allows",
	"Manager.rescheduleAntigravityRefreshLoop":         "queues background refresh rescheduling by ID on config reload; serves no request",
	"Manager.snapshotAuths":                            "copies the pool for scheduler rebuilds; " + schedulerPicksFilter,
	"authAutoRefreshLoop.rebuild":                      "schedules background token refreshes, serves no request",
}

// A filtered loop cannot hide a second bare loop or one in its closure.
const keyAllowlistBypassFixture = `package auth
func (m *Manager) keyAllowlistBypass(eligibility authSelectionEligibility) *Auth {
	for _, auth := range m.auths {
		if !eligibility.allows(auth, "") {
			continue
		}
		return auth
	}
	for _, auth := range m.auths {
		return auth
	}
	return nil
}
func (m *Manager) keyAllowlistBypassClosure(eligibility authSelectionEligibility) func() *Auth {
	for _, auth := range m.auths {
		if !eligibility.allows(auth, "") {
			return nil
		}
	}
	return func() *Auth {
		for _, auth := range m.auths {
			return auth
		}
		return nil
	}
}
`

// A video prefilter subtracts IDs from an initially empty request-local
// exclusion set. Do not scope that subtraction to a snapshot of the client-key
// policy: a subsequent scheduler pick can observe a newer policy. Match the
// complete statement (not its enclosing function) and require the exclusion
// map's local declaration. Any extra work or refactor requires fresh review.
func keyAllowlistVideoExclusionOnly(unit ast.Node, loop *ast.RangeStmt) bool {
	if len(loop.Body.List) != 1 {
		return false
	}
	guard, ok := loop.Body.List[0].(*ast.IfStmt)
	if !ok || len(guard.Body.List) != 1 {
		return false
	}
	assign, ok := guard.Body.List[0].(*ast.AssignStmt)
	if !ok || len(assign.Lhs) != 1 {
		return false
	}
	index, ok := assign.Lhs[0].(*ast.IndexExpr)
	if !ok {
		return false
	}
	tried, ok := index.X.(*ast.Ident)
	if !ok || tried.Obj == nil {
		return false
	}
	decl, ok := tried.Obj.Decl.(*ast.AssignStmt)
	if !ok || decl.Pos() < unit.Pos() || decl.End() >= loop.Pos() {
		return false
	}
	// Any preceding use could have reassigned, populated, or exposed the
	// map. Inspect closures too: merely capturing it earlier is refused.
	pristine := true
	ast.Inspect(unit, func(node ast.Node) bool {
		if node == nil || node.Pos() >= loop.Pos() || node == decl {
			return false
		}
		if ident, ok := node.(*ast.Ident); ok && ident.Obj == tried.Obj {
			pristine = false
		}
		return pristine
	})
	if !pristine {
		return false
	}
	return keyAllowlistCanonical(decl) == "tried := make(map[string]struct{})" &&
		keyAllowlistCanonical(loop) == `for id, candidate := range m.auths {
	if candidate.Provider == "codex" && !SupportsCodexVideo(ctx, candidate, opts.Headers) {
		tried[id] = struct{}{}
	}
}`
}

func keyAllowlistCanonical(node ast.Node) string {
	var buf bytes.Buffer
	if err := format.Node(&buf, token.NewFileSet(), node); err != nil {
		return ""
	}
	return buf.String()
}

// The plugin refresher registration only queues background rescheduling by
// credential ID. Match the exact refresh-loop guard and body, not the whole
// method, so additional work or another pool loop still needs review.
func keyAllowlistPluginRefreshOnly(name string, unit ast.Node, loop *ast.RangeStmt) bool {
	if name != "Manager.SetPluginAuthRefresher" {
		return false
	}
	body, ok := unit.(*ast.BlockStmt)
	if !ok {
		return false
	}
	for _, stmt := range body.List {
		guard, ok := stmt.(*ast.IfStmt)
		if !ok || len(guard.Body.List) != 1 || guard.Body.List[0] != loop {
			continue
		}
		return keyAllowlistCanonical(guard) == `if loop := m.refreshLoop; loop != nil {
	for id, a := range m.auths {
		if strings.EqualFold(authAttribute(a, AttributePluginOwned), "true") {
			loop.queueReschedule(id)
		}
	}
}`
	}
	return false
}

// keyAllowlistLoopsWithoutAllows type-checks the package from source and
// returns every unit holding a range statement over the Manager's credential
// pool (Manager.auths) whose own body calls no allowlist predicate:
// authSelectionEligibility.allows, or clientKeyAllowlist.allows where a path
// applies the allowlist alone. A unit is a function, named Receiver.name, or a
// closure, named after its parent plus .funcN in source order; a closure's
// calls do not count for its parent's loops, nor the parent's for the
// closure's. Imports resolve to empty packages and type errors are ignored,
// since every type it needs is declared here.
//
// Not seen: an indexed lookup (m.auths[id]), an alias of the map, the map
// passed to a helper, a loop over a copy (snapshotAuths, List), and the
// scheduler's own pools and pickers, which match every entry on a nil
// predicate. The indexed reads refresh state for an already selected ID, guard
// registration publication, or clean up reloads, and IDsByProvider feeds
// background Copilot catalog refresh. None chooses a request credential
// outside allows; that remains a review obligation on each bump, not
// something this test checks.
func keyAllowlistLoopsWithoutAllows(t *testing.T, fixture bool) []string {
	t.Helper()
	fileSet := token.NewFileSet()
	var files []*ast.File
	paths, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range paths {
		if strings.HasSuffix(path, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fileSet, path, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, file)
	}
	if fixture {
		file, err := parser.ParseFile(fileSet, "zz_bypass_fixture.go", keyAllowlistBypassFixture, 0)
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, file)
	}
	info := &types.Info{Types: map[ast.Expr]types.TypeAndValue{}, Uses: map[*ast.Ident]types.Object{}}
	config := types.Config{Error: func(error) {}, Importer: emptyImporter{}}
	pkg, _ := config.Check("auth", fileSet, files, info)
	lookup := func(name string) types.Object {
		object := pkg.Scope().Lookup(name)
		if object == nil {
			t.Fatalf("%s is no longer declared in sdk/cliproxy/auth; re-derive this check", name)
		}
		return object
	}
	predicates := map[types.Object]bool{lookup("authSelectionEligibility"): true, lookup("clientKeyAllowlist"): true}
	var pool types.Object
	if manager, ok := lookup("Manager").Type().Underlying().(*types.Struct); ok {
		for i := 0; i < manager.NumFields(); i++ {
			if manager.Field(i).Name() == "auths" {
				pool = manager.Field(i)
			}
		}
	}
	if pool == nil {
		t.Fatal("Manager.auths is no longer the credential pool; re-derive this check")
	}
	rangesPool := func(expr ast.Expr) (found bool) {
		ast.Inspect(expr, func(node ast.Node) bool {
			if ident, ok := node.(*ast.Ident); ok && info.Uses[ident] == pool {
				found = true
			}
			return !found
		})
		return found
	}
	isPredicate := func(node ast.Node) bool {
		call, ok := node.(*ast.CallExpr)
		if !ok {
			return false
		}
		selector, ok := call.Fun.(*ast.SelectorExpr)
		if !ok || selector.Sel.Name != "allows" {
			return false
		}
		receiver := info.TypeOf(selector.X)
		if pointer, ok := receiver.(*types.Pointer); ok {
			receiver = pointer.Elem()
		}
		named, ok := receiver.(*types.Named)
		return ok && predicates[named.Obj()]
	}
	callsPredicate := func(body ast.Node) (found bool) {
		ast.Inspect(body, func(node ast.Node) bool {
			if _, ok := node.(*ast.FuncLit); ok {
				return false
			}
			found = found || isPredicate(node)
			return !found
		})
		return found
	}
	var found []string
	var scan func(name string, unit ast.Node)
	scan = func(name string, unit ast.Node) {
		closures, bare := 0, false
		ast.Inspect(unit, func(node ast.Node) bool {
			switch node := node.(type) {
			case *ast.FuncLit:
				closures++
				scan(fmt.Sprintf("%s.func%d", name, closures), node.Body)
				return false
			case *ast.RangeStmt:
				if rangesPool(node.X) && !callsPredicate(node.Body) && !keyAllowlistVideoExclusionOnly(unit, node) && !keyAllowlistPluginRefreshOnly(name, unit, node) {
					bare = true
				}
			}
			return true
		})
		if bare {
			found = append(found, name)
		}
	}
	for _, file := range files {
		for _, decl := range file.Decls {
			function, ok := decl.(*ast.FuncDecl)
			if !ok {
				// Package-level closures, named after their file.
				scan(fileSet.File(decl.Pos()).Name(), decl)
				continue
			}
			if function.Body == nil {
				continue
			}
			name := function.Name.Name
			if function.Recv != nil && len(function.Recv.List) == 1 {
				receiver := function.Recv.List[0].Type
				if star, ok := receiver.(*ast.StarExpr); ok {
					receiver = star.X
				}
				if ident, ok := receiver.(*ast.Ident); ok {
					name = ident.Name + "." + name
				}
			}
			scan(name, function.Body)
		}
	}
	sort.Strings(found)
	return found
}

type emptyImporter struct{}

func (emptyImporter) Import(path string) (*types.Package, error) {
	if path == "unsafe" {
		return types.Unsafe, nil
	}
	pkg := types.NewPackage(path, filepath.Base(path))
	pkg.MarkComplete()
	return pkg, nil
}

func TestKeyAllowlistVideoExclusionMustOnlySubtract(t *testing.T) {
	const source = `package auth
func (m *Manager) sample() {
	tried := make(map[string]struct{})
	for id, candidate := range m.auths {
		if candidate.Provider == "codex" && !SupportsCodexVideo(ctx, candidate, opts.Headers) {
			tried[id] = struct{}{}
		}
	}
}`
	for _, tc := range []struct {
		name, old, replacement string
		want                   bool
	}{
		{name: "subtract-only", want: true},
		{"dispatch", "tried[id] = struct{}{}", "dispatch(candidate); tried[id] = struct{}{}", false},
		{"introduce alternate selection", "tried[id] = struct{}{}", "tried[id] = struct{}{}; selected = candidate", false},
		{"write a different index", "tried[id]", "tried[candidate.ID]", false},
		{"reuse another map", "tried := make(map[string]struct{})", "tried := selected", false},
		{"prior escape", "for id, candidate", "expose(tried); for id, candidate", false},
		{"prior population", "for id, candidate", "tried[\"first\"] = struct{}{}; for id, candidate", false},
		{"alternate branch", "tried[id] = struct{}{}", "tried[id] = struct{}{} } else { dispatch(candidate)", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			input := source
			if tc.old != "" {
				input = strings.Replace(source, tc.old, tc.replacement, 1)
				if input == source {
					t.Fatal("mutation not applied")
				}
			}
			file, err := parser.ParseFile(token.NewFileSet(), "fixture.go", input, 0)
			if err != nil {
				t.Fatal(err)
			}
			unit := file.Decls[0].(*ast.FuncDecl).Body
			loop := unit.List[len(unit.List)-1].(*ast.RangeStmt)
			if got := keyAllowlistVideoExclusionOnly(unit, loop); got != tc.want {
				t.Fatalf("exclusion-only = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestKeyAllowlistPluginRefreshMustOnlyReschedule(t *testing.T) {
	const source = `package auth
func (m *Manager) SetPluginAuthRefresher() {
	if loop := m.refreshLoop; loop != nil {
		for id, a := range m.auths {
			if strings.EqualFold(authAttribute(a, AttributePluginOwned), "true") {
				loop.queueReschedule(id)
			}
		}
	}
}`
	for _, tc := range []struct {
		name, method, old, replacement string
		want                           bool
	}{
		{name: "reschedule only", method: "Manager.SetPluginAuthRefresher", want: true},
		{name: "different method", method: "Manager.dispatch"},
		{name: "alternate call", method: "Manager.SetPluginAuthRefresher", old: "loop.queueReschedule(id)", replacement: "dispatch(a)"},
		{name: "extra work", method: "Manager.SetPluginAuthRefresher", old: "loop.queueReschedule(id)", replacement: "loop.queueReschedule(id); dispatch(a)"},
		{name: "different receiver", method: "Manager.SetPluginAuthRefresher", old: "loop := m.refreshLoop", replacement: "loop := anotherLoop"},
		{name: "extra branch", method: "Manager.SetPluginAuthRefresher", old: "loop.queueReschedule(id)", replacement: "loop.queueReschedule(id) } else { dispatch(a)"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			input := source
			if tc.old != "" {
				input = strings.Replace(source, tc.old, tc.replacement, 1)
				if input == source {
					t.Fatal("mutation not applied")
				}
			}
			file, err := parser.ParseFile(token.NewFileSet(), "fixture.go", input, 0)
			if err != nil {
				t.Fatal(err)
			}
			unit := file.Decls[0].(*ast.FuncDecl).Body
			loop := unit.List[0].(*ast.IfStmt).Body.List[0].(*ast.RangeStmt)
			if got := keyAllowlistPluginRefreshOnly(tc.method, unit, loop); got != tc.want {
				t.Fatalf("refresh-only = %v, want %v", got, tc.want)
			}
		})
	}
	t.Run("second bare loop", func(t *testing.T) {
		input := strings.TrimSuffix(source, "}") + "for _, a := range m.auths { dispatch(a) }\n}"
		file, err := parser.ParseFile(token.NewFileSet(), "fixture.go", input, 0)
		if err != nil {
			t.Fatal(err)
		}
		unit := file.Decls[0].(*ast.FuncDecl).Body
		loop := unit.List[1].(*ast.RangeStmt)
		if keyAllowlistPluginRefreshOnly("Manager.SetPluginAuthRefresher", unit, loop) {
			t.Fatal("a second bare loop was exempted")
		}
	})
}

func TestKeyAllowlistCandidateLoopsCallAllows(t *testing.T) {
	var flagged []string
	for _, name := range keyAllowlistLoopsWithoutAllows(t, true) {
		if strings.HasPrefix(name, "Manager.keyAllowlistBypass") {
			flagged = append(flagged, name)
		}
	}
	want := "Manager.keyAllowlistBypass Manager.keyAllowlistBypassClosure.func1"
	if got := strings.Join(flagged, " "); got != want {
		t.Fatalf("bare candidate loops flagged: got %q, want %q", got, want)
	}

	present := map[string]bool{}
	for _, name := range keyAllowlistLoopsWithoutAllows(t, false) {
		present[name] = true
		if _, ok := keyAllowlistLoopExemptions[name]; !ok {
			t.Errorf("%s has a loop over Manager.auths whose body calls no allowlist predicate: filter that loop through authSelectionEligibility.allows, or exempt the unit in keyAllowlistLoopExemptions with the reason it does not choose a request's credential", name)
		}
	}
	for name := range keyAllowlistLoopExemptions {
		if !present[name] {
			t.Errorf("exemption %s no longer matches a loop; delete it", name)
		}
	}
}
