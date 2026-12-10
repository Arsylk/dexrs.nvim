package lsp

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func repoRoot() string {
	_, file, _, _ := runtime.Caller(0)
	return filepath.Dir(filepath.Dir(filepath.Dir(filepath.Dir(file))))
}

type client struct {
	t   *testing.T
	w   io.Writer
	tr  *transport
	seq int
}

func startLSP(t *testing.T, opts Options) (*client, func()) {
	t.Helper()
	cr, sw := io.Pipe()
	sr, cw := io.Pipe()
	done := make(chan error, 1)
	go func() {
		done <- Serve(opts, sr, sw)
	}()
	c := &client{t: t, w: cw, tr: newTransport(cr, io.Discard)}
	cleanup := func() {
		_ = c.call("shutdown", nil, nil)
		c.notify("exit", nil)
		cw.Close()
		cr.Close()
		<-done
	}
	return c, cleanup
}

func (c *client) sendRaw(v any) {
	c.t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		c.t.Fatal(err)
	}
	if _, err := fmt.Fprintf(c.w, "Content-Length: %d\r\n\r\n%s", len(b), b); err != nil {
		c.t.Fatal(err)
	}
}

func (c *client) notify(method string, params any) {
	c.t.Helper()
	c.sendRaw(map[string]any{"jsonrpc": "2.0", "method": method, "params": params})
}

func (c *client) call(method string, params any, out any) *rpcError {
	c.t.Helper()
	c.seq++
	id := c.seq
	c.sendRaw(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	for {
		raw, err := c.tr.read()
		if err != nil {
			c.t.Fatalf("reading response for %s: %v", method, err)
		}
		var msg rpcMessage
		if err := json.Unmarshal(raw, &msg); err != nil {
			c.t.Fatal(err)
		}
		// Skip server notifications (e.g. publishDiagnostics, $/progress) and server requests
		if msg.Method != "" {
			continue
		}
		var respID int
		if err := json.Unmarshal(msg.ID, &respID); err != nil || respID != id {
			continue
		}
		if msg.Error != nil {
			return msg.Error
		}
		if out != nil && msg.Result != nil {
			rb, _ := json.Marshal(msg.Result)
			if err := json.Unmarshal(rb, out); err != nil {
				c.t.Fatalf("decoding %s result: %v (%s)", method, err, string(rb))
			}
		}
		return nil
	}
}

func findPos(t *testing.T, path, substr string, delta int) (int, int) {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	line := 0
	for sc.Scan() {
		if idx := strings.Index(sc.Text(), substr); idx >= 0 {
			return line, idx + delta
		}
		line++
	}
	t.Fatalf("%q not found in %s", substr, path)
	return 0, 0
}

func TestLSPFullSuite(t *testing.T) {
	fx := filepath.Join(repoRoot(), "tests", "fixture")
	exportDir := filepath.Join(fx, "multidex")
	apk := filepath.Join(fx, "multidex.apk")

	c, closeFn := startLSP(t, Options{Export: exportDir, Input: apk})
	defer closeFn()

	// 1. initialize
	var initRes struct {
		Capabilities map[string]any `json:"capabilities"`
	}
	if err := c.call("initialize", map[string]any{
		"rootUri": pathToURI(exportDir),
	}, &initRes); err != nil {
		t.Fatalf("initialize error: %+v", err)
	}
	if initRes.Capabilities["positionEncoding"] != "utf-16" {
		t.Errorf("expected utf-16 encoding, got %v", initRes.Capabilities["positionEncoding"])
	}
	c.notify("initialized", map[string]any{})

	caller := filepath.Join(exportDir, "fixtures", "multidex", "Caller.java")
	callee := filepath.Join(exportDir, "fixtures", "multidex", "Callee.java")
	baseShape := filepath.Join(exportDir, "fixtures", "shapes", "BaseShape.java")
	circle := filepath.Join(exportDir, "fixtures", "shapes", "Circle.java")

	c.notify("textDocument/didOpen", map[string]any{
		"textDocument": map[string]any{"uri": pathToURI(caller), "languageId": "java", "version": 1, "text": ""},
	})

	// 2. definition: Caller -> Callee.compute
	line, ch := findPos(t, caller, "Callee.compute", len("Callee."))
	var defs []LocationLink
	if err := c.call("textDocument/definition", TextDocumentPositionParams{
		TextDocument: TextDocumentIdentifier{URI: pathToURI(caller)},
		Position:     Position{Line: line, Character: ch},
	}, &defs); err != nil {
		t.Fatalf("definition error: %+v", err)
	}
	if len(defs) != 1 || uriToPath(defs[0].TargetURI) != callee {
		t.Fatalf("expected definition in %s, got %+v", callee, defs)
	}

	// 3. references: Callee.compute -> Caller
	cline, cch := findPos(t, callee, "int compute(", len("int "))
	var refs []Location
	if err := c.call("textDocument/references", ReferenceParams{
		TextDocument: TextDocumentIdentifier{URI: pathToURI(callee)},
		Position:     Position{Line: cline, Character: cch},
		Context:      ReferenceContext{IncludeDeclaration: false},
	}, &refs); err != nil {
		t.Fatalf("references error: %+v", err)
	}
	if len(refs) == 0 || uriToPath(refs[0].URI) != caller {
		t.Fatalf("expected reference in %s, got %+v", caller, refs)
	}

	// 4. hover: Markdown with descriptor
	var hov Hover
	if err := c.call("textDocument/hover", TextDocumentPositionParams{
		TextDocument: TextDocumentIdentifier{URI: pathToURI(callee)},
		Position:     Position{Line: cline, Character: cch},
	}, &hov); err != nil {
		t.Fatalf("hover error: %+v", err)
	}
	if hov.Contents.Kind != "markdown" || !strings.Contains(hov.Contents.Value, "Lfixtures/multidex/Callee;->compute") {
		t.Fatalf("unexpected hover: %+v", hov)
	}

	// 5. documentSymbol: hierarchical tree (Callee -> compute, NAME, ...)
	var dsyms []DocumentSymbol
	if err := c.call("textDocument/documentSymbol", map[string]any{
		"textDocument": TextDocumentIdentifier{URI: pathToURI(callee)},
	}, &dsyms); err != nil {
		t.Fatalf("documentSymbol error: %+v", err)
	}
	if len(dsyms) == 0 || dsyms[0].Name != "Callee" || len(dsyms[0].Children) == 0 {
		t.Fatalf("unexpected documentSymbol tree: %+v", dsyms)
	}

	// 6. workspace/symbol
	var wsyms []SymbolInformation
	if err := c.call("workspace/symbol", map[string]any{"query": "Callee"}, &wsyms); err != nil {
		t.Fatalf("workspace/symbol error: %+v", err)
	}
	if len(wsyms) == 0 {
		t.Fatalf("expected workspace symbols for Callee")
	}

	// 7. callHierarchy: prepare on Callee.compute -> incoming from Caller
	var chItems []CallHierarchyItem
	if err := c.call("textDocument/prepareCallHierarchy", TextDocumentPositionParams{
		TextDocument: TextDocumentIdentifier{URI: pathToURI(callee)},
		Position:     Position{Line: cline, Character: cch},
	}, &chItems); err != nil || len(chItems) == 0 {
		t.Fatalf("prepareCallHierarchy failed: err=%+v items=%+v", err, chItems)
	}
	var incoming []CallHierarchyIncomingCall
	if err := c.call("callHierarchy/incomingCalls", map[string]any{"item": chItems[0]}, &incoming); err != nil {
		t.Fatalf("incomingCalls failed: %+v", err)
	}
	if len(incoming) == 0 || uriToPath(incoming[0].From.URI) != caller {
		t.Fatalf("expected incoming call from %s, got %+v", caller, incoming)
	}

	// 8. typeHierarchy & implementations: BaseShape <-> Circle
	bsLine, bsCh := findPos(t, baseShape, "class BaseShape", len("class "))
	var impls []LocationLink
	if err := c.call("textDocument/implementation", TextDocumentPositionParams{
		TextDocument: TextDocumentIdentifier{URI: pathToURI(baseShape)},
		Position:     Position{Line: bsLine, Character: bsCh},
	}, &impls); err != nil || len(impls) == 0 {
		t.Fatalf("implementation failed: err=%+v impls=%+v", err, impls)
	}

	var thItems []TypeHierarchyItem
	if err := c.call("textDocument/prepareTypeHierarchy", TextDocumentPositionParams{
		TextDocument: TextDocumentIdentifier{URI: pathToURI(circle)},
		Position:     Position{Line: 2, Character: 15},
	}, &thItems); err != nil || len(thItems) == 0 {
		t.Fatalf("prepareTypeHierarchy failed: err=%+v items=%+v", err, thItems)
	}
	var sups []TypeHierarchyItem
	if err := c.call("typeHierarchy/supertypes", map[string]any{"item": thItems[0]}, &sups); err != nil || len(sups) == 0 {
		t.Fatalf("supertypes failed: err=%+v sups=%+v", err, sups)
	}

	// 9. codeLens & codeAction
	var lenses []CodeLens
	if err := c.call("textDocument/codeLens", map[string]any{
		"textDocument": TextDocumentIdentifier{URI: pathToURI(callee)},
	}, &lenses); err != nil || len(lenses) == 0 {
		t.Fatalf("codeLens failed: err=%+v lenses=%+v", err, lenses)
	}
	var actions []CodeAction
	if err := c.call("textDocument/codeAction", map[string]any{
		"textDocument": TextDocumentIdentifier{URI: pathToURI(callee)},
		"range":        Range{Start: Position{cline, cch}, End: Position{cline, cch}},
	}, &actions); err != nil || len(actions) == 0 {
		t.Fatalf("codeAction failed: err=%+v actions=%+v", err, actions)
	}

	// 10. custom dexrs/status
	var st map[string]any
	if err := c.call("dexrs/status", nil, &st); err != nil || st["root"] == nil {
		t.Fatalf("dexrs/status failed: err=%+v st=%+v", err, st)
	}
}

func TestLSPWithNavJSONLAndInlayHints(t *testing.T) {
	dexrsBin := "/opt/github/dex-rs/target-user/release/dexrs"
	deobfDex := "/opt/github/dex-rs/fixtures/dex/deobf-overhaul.dex"
	if _, err := os.Stat(dexrsBin); err != nil {
		t.Skip("dexrs CLI not present")
	}
	if _, err := os.Stat(deobfDex); err != nil {
		t.Skip("deobf fixture not present")
	}
	out := t.TempDir()
	cmd := exec.Command(dexrsBin, "export", "-o", out, "--nav", "--rename-short", "--plugins", "string-decrypt,smart-naming", "--no-jdk-helper", deobfDex)
	if b, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("export failed: %v\n%s", err, string(b))
	}
	c, closeFn := startLSP(t, Options{Export: out, Input: deobfDex})
	defer closeFn()

	if err := c.call("initialize", map[string]any{"rootUri": pathToURI(out)}, nil); err != nil {
		t.Fatalf("initialize error: %+v", err)
	}
	c.notify("initialized", map[string]any{})

	// Find any .java file with renames and verify inlayHint returns non-empty hints.
	var javaFiles []string
	filepath.Walk(out, func(p string, info os.FileInfo, err error) error {
		if err == nil && !info.IsDir() && strings.HasSuffix(p, ".java") {
			javaFiles = append(javaFiles, p)
		}
		return nil
	})
	foundHint := false
	for _, jf := range javaFiles {
		var hints []InlayHint
		if err := c.call("textDocument/inlayHint", map[string]any{
			"textDocument": TextDocumentIdentifier{URI: pathToURI(jf)},
			"range":        Range{Start: Position{0, 0}, End: Position{5000, 0}},
		}, &hints); err == nil && len(hints) > 0 {
			foundHint = true
			break
		}
	}
	if !foundHint {
		t.Fatalf("expected at least one rename inlay hint across %d exported files", len(javaFiles))
	}
}
