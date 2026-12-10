package lsp

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"

	"dexrsnav/internal/index"
	"dexrsnav/internal/server"
)

// Options configures the LSP server.
type Options struct {
	Export string
	Input  string
	Force  bool
}

// settings holds user-configurable LSP settings (from initializationOptions or workspace/didChangeConfiguration).
type settings struct {
	InlayHints  bool
	CodeLens    bool
	Diagnostics bool
}

func defaultSettings() settings {
	return settings{
		InlayHints:  true,
		CodeLens:    true,
		Diagnostics: true,
	}
}

// Server is the dexrs-nav LSP 3.17 server.
type Server struct {
	tr   *transport
	opts Options

	mu          sync.RWMutex
	srv         *server.Server
	root        string
	input       string
	loadErr     error
	initialized bool
	shutdown    bool
	openDocs    map[string]string // uri -> path
	cfg         settings
	canProgress bool
	nextReqID   atomic.Int64

	readyCh chan struct{}
	readyMu sync.Mutex
}

// Serve runs the LSP server over r (stdin) and w (stdout).
func Serve(opts Options, r io.Reader, w io.Writer) error {
	s := &Server{
		tr:       newTransport(r, w),
		opts:     opts,
		openDocs: map[string]string{},
		cfg:      defaultSettings(),
		readyCh:  make(chan struct{}),
	}
	return s.loop()
}

func (s *Server) loop() error {
	for {
		raw, err := s.tr.read()
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
		var msg rpcMessage
		if err := json.Unmarshal(raw, &msg); err != nil {
			continue
		}
		// Ignore client responses to server-initiated requests (e.g. window/workDoneProgress/create).
		if msg.Method == "" {
			continue
		}
		if msg.Method == "exit" {
			return nil
		}
		if len(msg.ID) == 0 {
			s.handleNotification(msg.Method, msg.Params)
			continue
		}
		// Requests: initialize & shutdown run synchronously; query requests run concurrently once ready.
		if msg.Method == "initialize" || msg.Method == "shutdown" {
			res, rerr := s.handleRequest(msg.Method, msg.Params)
			s.reply(msg.ID, res, rerr)
			continue
		}
		go func(id json.RawMessage, method string, params json.RawMessage) {
			res, rerr := s.handleRequest(method, params)
			s.reply(id, res, rerr)
		}(msg.ID, msg.Method, msg.Params)
	}
}

func (s *Server) reply(id json.RawMessage, result any, err *rpcError) {
	resp := rpcMessage{
		JSONRPC: "2.0",
		ID:      id,
	}
	if err != nil {
		resp.Error = err
	} else {
		resp.Result = result
	}
	_ = s.tr.write(resp)
}

func (s *Server) notify(method string, params any) {
	b, err := json.Marshal(params)
	if err != nil {
		return
	}
	_ = s.tr.write(rpcMessage{
		JSONRPC: "2.0",
		Method:  method,
		Params:  b,
	})
}

func (s *Server) sendServerRequest(method string, params any) {
	id := s.nextReqID.Add(1)
	rawID, _ := json.Marshal(id)
	b, err := json.Marshal(params)
	if err != nil {
		return
	}
	_ = s.tr.write(rpcMessage{
		JSONRPC: "2.0",
		ID:      rawID,
		Method:  method,
		Params:  b,
	})
}

func findExportRoot(start string) string {
	if start == "" {
		return ""
	}
	p, err := filepath.Abs(start)
	if err != nil {
		p = start
	}
	if st, err := os.Stat(p); err == nil && !st.IsDir() {
		p = filepath.Dir(p)
	}
	for {
		rp := filepath.Join(p, "report.json")
		if b, err := os.ReadFile(rp); err == nil {
			head := string(b)
			if len(head) > 512 {
				head = head[:512]
			}
			if strings.Contains(head, `"tool"`) && strings.Contains(head, `"dex-rs`) {
				return p
			}
		}
		parent := filepath.Dir(p)
		if parent == p {
			return ""
		}
		p = parent
	}
}

func (s *Server) applySettings(raw json.RawMessage) {
	if len(raw) == 0 {
		return
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return
	}
	// Support both top-level and nested {"dexrs": {...}}
	if sub, ok := m["dexrs"].(map[string]any); ok {
		m = sub
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if v, ok := m["inlayHints"].(bool); ok {
		s.cfg.InlayHints = v
	}
	if v, ok := m["inlay_hints"].(bool); ok {
		s.cfg.InlayHints = v
	}
	if v, ok := m["codeLens"].(bool); ok {
		s.cfg.CodeLens = v
	}
	if v, ok := m["code_lens"].(bool); ok {
		s.cfg.CodeLens = v
	}
	if v, ok := m["diagnostics"].(bool); ok {
		s.cfg.Diagnostics = v
	}
	if v, ok := m["input"].(string); ok && v != "" {
		s.input = v
	}
}

func (s *Server) startLoad(root, input string, force bool) {
	s.readyMu.Lock()
	ch := make(chan struct{})
	s.readyCh = ch
	s.readyMu.Unlock()

	go func() {
		defer close(ch)
		token := fmt.Sprintf("dexrs-index-%d", s.nextReqID.Add(1))
		progressStarted := false
		startProgress := func() {
			if progressStarted || !s.canProgress {
				return
			}
			progressStarted = true
			s.sendServerRequest("window/workDoneProgress/create", map[string]any{"token": token})
			s.notify("$/progress", map[string]any{
				"token": token,
				"value": map[string]any{
					"kind":    "begin",
					"title":   "dexrs",
					"message": "Indexing " + filepath.Base(root),
				},
			})
		}

		x, built, err := index.Open(root, input, force, func(phase string, done, total int) {
			startProgress()
			if !s.canProgress {
				return
			}
			val := map[string]any{
				"kind":    "report",
				"message": fmt.Sprintf("Indexing %s (%d/%d)", phase, done, total),
			}
			if total > 0 {
				val["percentage"] = min(99, (100*done)/total)
			}
			s.notify("$/progress", map[string]any{"token": token, "value": val})
		})

		if progressStarted {
			msg := "Index ready"
			if err != nil {
				msg = "Index failed: " + err.Error()
			} else if x != nil {
				msg = fmt.Sprintf("Ready (%d units, %d decls)", x.Meta.Files, x.Meta.Decls)
			}
			s.notify("$/progress", map[string]any{
				"token": token,
				"value": map[string]any{
					"kind":    "end",
					"message": msg,
				},
			})
		}

		s.mu.Lock()
		if err != nil {
			s.loadErr = err
			s.srv = nil
		} else {
			s.loadErr = nil
			s.srv = server.New(x)
			s.root = x.Root
			s.input = x.Meta.Input
		}
		docs := make(map[string]string, len(s.openDocs))
		for k, v := range s.openDocs {
			docs[k] = v
		}
		s.mu.Unlock()

		_ = built
		if err == nil {
			for uri, path := range docs {
				s.publishDiagnostics(uri, path)
			}
		}
	}()
}

func (s *Server) waitServer() (*server.Server, error) {
	s.readyMu.Lock()
	ch := s.readyCh
	s.readyMu.Unlock()
	<-ch
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.loadErr != nil {
		return nil, s.loadErr
	}
	if s.srv == nil {
		return nil, errors.New("dexrs index not loaded (not inside a dex-rs export)")
	}
	return s.srv, nil
}

func (s *Server) publishDiagnostics(uri, path string) {
	s.mu.RLock()
	srv := s.srv
	enabled := s.cfg.Diagnostics
	s.mu.RUnlock()
	if srv == nil || !enabled {
		return
	}
	diags, err := srv.LSPDiagnostics(path)
	if err != nil {
		return
	}
	out := make([]Diagnostic, len(diags))
	for i, d := range diags {
		out[i] = Diagnostic{
			Range:    toRange(d.Range),
			Severity: d.Severity,
			Code:     d.Code,
			Source:   d.Source,
			Message:  d.Message,
		}
	}
	s.notify("textDocument/publishDiagnostics", map[string]any{
		"uri":         uri,
		"diagnostics": out,
	})
}

func (s *Server) handleNotification(method string, params json.RawMessage) {
	switch method {
	case "initialized":
		// Nothing extra required; diagnostics publish when index finishes loading.
	case "textDocument/didOpen":
		var p struct {
			TextDocument TextDocumentItem `json:"textDocument"`
		}
		if json.Unmarshal(params, &p) == nil && p.TextDocument.URI != "" {
			path := uriToPath(p.TextDocument.URI)
			s.mu.Lock()
			s.openDocs[p.TextDocument.URI] = path
			needRoot := s.root == ""
			s.mu.Unlock()
			if needRoot {
				if root := findExportRoot(path); root != "" {
					s.mu.Lock()
					if s.root == "" {
						s.root = root
						s.mu.Unlock()
						s.startLoad(root, s.opts.Input, s.opts.Force)
					} else {
						s.mu.Unlock()
					}
				}
			}
			go func() {
				if _, err := s.waitServer(); err == nil {
					s.publishDiagnostics(p.TextDocument.URI, path)
				}
			}()
		}
	case "textDocument/didClose":
		var p struct {
			TextDocument TextDocumentIdentifier `json:"textDocument"`
		}
		if json.Unmarshal(params, &p) == nil && p.TextDocument.URI != "" {
			s.mu.Lock()
			delete(s.openDocs, p.TextDocument.URI)
			s.mu.Unlock()
			s.notify("textDocument/publishDiagnostics", map[string]any{
				"uri":         p.TextDocument.URI,
				"diagnostics": []Diagnostic{},
			})
		}
	case "workspace/didChangeConfiguration":
		var p struct {
			Settings json.RawMessage `json:"settings"`
		}
		if json.Unmarshal(params, &p) == nil {
			s.applySettings(p.Settings)
		}
	case "$/cancelRequest":
		// Queries are fast in-memory lookups; safe to ignore cancel.
	}
}

func (s *Server) handleRequest(method string, params json.RawMessage) (any, *rpcError) {
	switch method {
	case "initialize":
		return s.onInitialize(params)
	case "shutdown":
		s.mu.Lock()
		s.shutdown = true
		s.mu.Unlock()
		return nil, nil
	}

	s.mu.RLock()
	inited := s.initialized
	s.mu.RUnlock()
	if !inited {
		return nil, &rpcError{Code: errCodeServerNotInit, Message: "server not initialized"}
	}

	// Custom lifecycle commands that rebuild the index.
	if method == "dexrs/reindex" {
		return s.onReindex(params)
	}
	if method == "dexrs/setInput" {
		return s.onSetInput(params)
	}

	srv, err := s.waitServer()
	if err != nil {
		return nil, &rpcError{Code: errCodeInternalError, Message: err.Error()}
	}

	switch method {
	case "textDocument/definition", "textDocument/declaration":
		var p TextDocumentPositionParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		locs, err := srv.LSPDefinition(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character)
		if err != nil || len(locs) == 0 {
			return nil, nil
		}
		out := make([]LocationLink, len(locs))
		for i, l := range locs {
			out[i] = toLocationLink(l)
		}
		return out, nil

	case "textDocument/typeDefinition":
		var p TextDocumentPositionParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		locs, err := srv.LSPTypeDefinition(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character)
		if err != nil || len(locs) == 0 {
			return nil, nil
		}
		out := make([]LocationLink, len(locs))
		for i, l := range locs {
			out[i] = toLocationLink(l)
		}
		return out, nil

	case "textDocument/implementation":
		var p TextDocumentPositionParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		locs, err := srv.LSPImplementations(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character)
		if err != nil || len(locs) == 0 {
			return nil, nil
		}
		out := make([]LocationLink, len(locs))
		for i, l := range locs {
			out[i] = toLocationLink(l)
		}
		return out, nil

	case "textDocument/references":
		var p ReferenceParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		locs, err := srv.LSPReferences(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character, p.Context.IncludeDeclaration, false)
		if err != nil {
			return []Location{}, nil
		}
		out := make([]Location, len(locs))
		for i, l := range locs {
			out[i] = toLocation(l)
		}
		return out, nil

	case "textDocument/hover":
		var p TextDocumentPositionParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		res, err := srv.LSPHover(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character)
		if err != nil || res == nil || res.Markdown == "" {
			return nil, nil
		}
		h := Hover{
			Contents: MarkupContent{Kind: "markdown", Value: res.Markdown},
		}
		if res.Range != nil {
			r := toRange(*res.Range)
			h.Range = &r
		}
		return h, nil

	case "textDocument/documentSymbol":
		var p struct {
			TextDocument TextDocumentIdentifier `json:"textDocument"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		syms, err := srv.LSPDocumentSymbols(uriToPath(p.TextDocument.URI))
		if err != nil {
			return []DocumentSymbol{}, nil
		}
		out := make([]DocumentSymbol, len(syms))
		for i, ds := range syms {
			out[i] = toDocSymbol(ds)
		}
		return out, nil

	case "workspace/symbol":
		var p struct {
			Query string `json:"query"`
		}
		_ = json.Unmarshal(params, &p)
		syms := srv.LSPWorkspaceSymbols(p.Query, 200)
		out := make([]SymbolInformation, len(syms))
		for i, sym := range syms {
			out[i] = SymbolInformation{
				Name:          sym.Name,
				Kind:          sym.Kind,
				ContainerName: sym.ContainerName,
				Location: Location{
					URI:   pathToURI(sym.File),
					Range: toRange(sym.Range),
				},
			}
		}
		return out, nil

	case "textDocument/documentHighlight":
		var p TextDocumentPositionParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		hls, err := srv.LSPDocumentHighlights(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character)
		if err != nil || len(hls) == 0 {
			return []DocumentHighlight{}, nil
		}
		out := make([]DocumentHighlight, len(hls))
		for i, h := range hls {
			out[i] = DocumentHighlight{Range: toRange(h.Range), Kind: h.Kind}
		}
		return out, nil

	case "textDocument/prepareCallHierarchy":
		var p TextDocumentPositionParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		items, err := srv.LSPPrepareCallHierarchy(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character)
		if err != nil || len(items) == 0 {
			return nil, nil
		}
		out := make([]CallHierarchyItem, len(items))
		for i, it := range items {
			out[i] = toCallItem(it)
		}
		return out, nil

	case "callHierarchy/incomingCalls":
		var p struct {
			Item CallHierarchyItem `json:"item"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		edges := srv.LSPIncomingCalls(p.Item.Data.ID)
		out := make([]CallHierarchyIncomingCall, len(edges))
		for i, e := range edges {
			ranges := make([]Range, len(e.FromRanges))
			for j, r := range e.FromRanges {
				ranges[j] = toRange(r)
			}
			out[i] = CallHierarchyIncomingCall{From: toCallItem(e.Item), FromRanges: ranges}
		}
		return out, nil

	case "callHierarchy/outgoingCalls":
		var p struct {
			Item CallHierarchyItem `json:"item"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		edges := srv.LSPOutgoingCalls(p.Item.Data.ID)
		out := make([]CallHierarchyOutgoingCall, len(edges))
		for i, e := range edges {
			ranges := make([]Range, len(e.FromRanges))
			for j, r := range e.FromRanges {
				ranges[j] = toRange(r)
			}
			out[i] = CallHierarchyOutgoingCall{To: toCallItem(e.Item), FromRanges: ranges}
		}
		return out, nil

	case "textDocument/prepareTypeHierarchy":
		var p TextDocumentPositionParams
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		items, err := srv.LSPPrepareTypeHierarchy(uriToPath(p.TextDocument.URI), p.Position.Line, p.Position.Character)
		if err != nil || len(items) == 0 {
			return nil, nil
		}
		out := make([]TypeHierarchyItem, len(items))
		for i, it := range items {
			out[i] = toTypeItem(it)
		}
		return out, nil

	case "typeHierarchy/supertypes":
		var p struct {
			Item TypeHierarchyItem `json:"item"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		items := srv.LSPSupertypes(p.Item.Data.ID)
		out := make([]TypeHierarchyItem, len(items))
		for i, it := range items {
			out[i] = toTypeItem(it)
		}
		return out, nil

	case "typeHierarchy/subtypes":
		var p struct {
			Item TypeHierarchyItem `json:"item"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		items := srv.LSPSubtypes(p.Item.Data.ID)
		out := make([]TypeHierarchyItem, len(items))
		for i, it := range items {
			out[i] = toTypeItem(it)
		}
		return out, nil

	case "textDocument/inlayHint":
		s.mu.RLock()
		enabled := s.cfg.InlayHints
		s.mu.RUnlock()
		if !enabled {
			return []InlayHint{}, nil
		}
		var p struct {
			TextDocument TextDocumentIdentifier `json:"textDocument"`
			Range        Range                  `json:"range"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		hints, err := srv.LSPInlayHints(uriToPath(p.TextDocument.URI), p.Range.Start.Line, p.Range.End.Line)
		if err != nil || len(hints) == 0 {
			return []InlayHint{}, nil
		}
		out := make([]InlayHint, len(hints))
		for i, h := range hints {
			out[i] = InlayHint{
				Position:     Position{Line: h.Position.Line, Character: h.Position.Char},
				Label:        h.Label,
				Kind:         h.Kind,
				Tooltip:      h.Tooltip,
				PaddingLeft:  h.PadLeft,
				PaddingRight: h.PadRight,
			}
		}
		return out, nil

	case "textDocument/codeLens":
		s.mu.RLock()
		enabled := s.cfg.CodeLens
		s.mu.RUnlock()
		if !enabled {
			return []CodeLens{}, nil
		}
		var p struct {
			TextDocument TextDocumentIdentifier `json:"textDocument"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		lenses, err := srv.LSPCodeLenses(uriToPath(p.TextDocument.URI))
		if err != nil || len(lenses) == 0 {
			return []CodeLens{}, nil
		}
		out := make([]CodeLens, len(lenses))
		for i, l := range lenses {
			out[i] = CodeLens{
				Range: toRange(l.Range),
				Command: &Command{
					Title:     l.Title,
					Command:   l.Command,
					Arguments: l.Args,
				},
			}
		}
		return out, nil

	case "textDocument/codeAction":
		var p struct {
			TextDocument TextDocumentIdentifier `json:"textDocument"`
			Range        Range                  `json:"range"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, &rpcError{Code: errCodeInvalidParams, Message: err.Error()}
		}
		path := uriToPath(p.TextDocument.URI)
		actions := []CodeAction{
			{
				Title: "Dexrs: Toggle Smali view",
				Kind:  "source",
				Command: &Command{
					Title:     "Dexrs: Toggle Smali view",
					Command:   "dexrs.smali",
					Arguments: []any{path, p.Range.Start.Line, p.Range.Start.Character},
				},
			},
			{
				Title: "Dexrs: References (including overrides)",
				Kind:  "source",
				Command: &Command{
					Title:     "Dexrs: References (including overrides)",
					Command:   "dexrs.referencesSupers",
					Arguments: []any{path, p.Range.Start.Line, p.Range.Start.Character},
				},
			},
			{
				Title: "Dexrs: Show Member Info",
				Kind:  "source",
				Command: &Command{
					Title:     "Dexrs: Show Member Info",
					Command:   "dexrs.info",
					Arguments: []any{path, p.Range.Start.Line, p.Range.Start.Character},
				},
			},
			{
				Title: "Dexrs: Open Export Dashboard",
				Kind:  "source",
				Command: &Command{
					Title:   "Dexrs: Open Export Dashboard",
					Command: "dexrs.dashboard",
				},
			},
		}
		return actions, nil

	// Custom dexrs/* requests (allow Neovim to use ONE process for both LSP & dexrs extras).
	case "dexrs/status":
		return srv.StatusData(), nil
	case "dexrs/report":
		return srv.ReportData(), nil
	case "dexrs/fallbacks":
		res, err := srv.HandleRequest(&server.Request{Op: "fallbacks"})
		if err != nil {
			return nil, &rpcError{Code: errCodeInternalError, Message: err.Error()}
		}
		return res, nil
	case "dexrs/outline", "dexrs/info", "dexrs/smaliTarget", "dexrs/smaliLocate", "dexrs/fromSmali", "dexrs/referencesSupers":
		var req server.Request
		if len(params) > 0 {
			_ = json.Unmarshal(params, &req)
		}
		switch method {
		case "dexrs/outline":
			req.Op = "outline"
		case "dexrs/info":
			req.Op = "info"
		case "dexrs/smaliTarget":
			req.Op = "smali_target"
		case "dexrs/smaliLocate":
			req.Op = "smali_locate"
		case "dexrs/fromSmali":
			req.Op = "from_smali"
		case "dexrs/referencesSupers":
			req.Op = "references"
			req.IncludeSupers = true
		}
		res, err := srv.HandleRequest(&req)
		if err != nil {
			return nil, &rpcError{Code: errCodeInternalError, Message: err.Error()}
		}
		return res, nil

	default:
		return nil, &rpcError{Code: errCodeMethodNotFound, Message: "method not found: " + method}
	}
}

func (s *Server) onInitialize(params json.RawMessage) (any, *rpcError) {
	var p struct {
		RootURI               string `json:"rootUri"`
		RootPath              string `json:"rootPath"`
		InitializationOptions json.RawMessage `json:"initializationOptions"`
		WorkspaceFolders      []struct {
			URI string `json:"uri"`
		} `json:"workspaceFolders"`
		Capabilities struct {
			Window struct {
				WorkDoneProgress bool `json:"workDoneProgress"`
			} `json:"window"`
		} `json:"capabilities"`
	}
	_ = json.Unmarshal(params, &p)
	s.applySettings(p.InitializationOptions)

	root := s.opts.Export
	if root == "" && p.RootURI != "" {
		root = findExportRoot(uriToPath(p.RootURI))
	}
	if root == "" && p.RootPath != "" {
		root = findExportRoot(p.RootPath)
	}
	if root == "" {
		for _, wf := range p.WorkspaceFolders {
			if r := findExportRoot(uriToPath(wf.URI)); r != "" {
				root = r
				break
			}
		}
	}

	s.mu.Lock()
	s.initialized = true
	s.canProgress = p.Capabilities.Window.WorkDoneProgress
	s.root = root
	input := s.input
	if input == "" {
		input = s.opts.Input
	}
	s.mu.Unlock()

	if root != "" {
		s.startLoad(root, input, s.opts.Force)
	} else {
		// No root yet; will start loading on first didOpen. Close readyCh so non-doc queries don't hang.
		s.readyMu.Lock()
		close(s.readyCh)
		s.readyMu.Unlock()
	}

	return map[string]any{
		"serverInfo": map[string]any{
			"name":    "dexrs-nav",
			"version": "1.0.0",
		},
		"capabilities": map[string]any{
			"positionEncoding":        "utf-16",
			"textDocumentSync":        map[string]any{"openClose": true, "change": 0},
			"definitionProvider":      true,
			"declarationProvider":     true,
			"typeDefinitionProvider":  true,
			"implementationProvider":  true,
			"referencesProvider":      true,
			"hoverProvider":           true,
			"documentSymbolProvider":  true,
			"workspaceSymbolProvider": true,
			"documentHighlightProvider": true,
			"callHierarchyProvider":   true,
			"typeHierarchyProvider":   true,
			"inlayHintProvider":       true,
			"codeLensProvider":        map[string]any{"resolveProvider": false},
			"codeActionProvider":      map[string]any{"codeActionKinds": []string{"source"}},
		},
	}, nil
}

func (s *Server) onReindex(_ json.RawMessage) (any, *rpcError) {
	s.mu.RLock()
	root, input := s.root, s.input
	s.mu.RUnlock()
	if root == "" {
		return nil, &rpcError{Code: errCodeInternalError, Message: "no export root"}
	}
	s.startLoad(root, input, true)
	srv, err := s.waitServer()
	if err != nil {
		return nil, &rpcError{Code: errCodeInternalError, Message: err.Error()}
	}
	return srv.StatusData(), nil
}

func (s *Server) onSetInput(params json.RawMessage) (any, *rpcError) {
	var p struct {
		Input string `json:"input"`
	}
	if err := json.Unmarshal(params, &p); err != nil || p.Input == "" {
		return nil, &rpcError{Code: errCodeInvalidParams, Message: "input path required"}
	}
	s.mu.RLock()
	root := s.root
	s.mu.RUnlock()
	if root == "" {
		return nil, &rpcError{Code: errCodeInternalError, Message: "no export root"}
	}
	s.startLoad(root, p.Input, false)
	srv, err := s.waitServer()
	if err != nil {
		return nil, &rpcError{Code: errCodeInternalError, Message: err.Error()}
	}
	return srv.StatusData(), nil
}
