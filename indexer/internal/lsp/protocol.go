// Package lsp implements a Language Server Protocol (LSP 3.17) server over stdio
// backed by dexrs-nav's navigation index.
package lsp

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"dexrsnav/internal/server"
)

// JSON-RPC 2.0 wire types.
type rpcMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

const (
	errCodeParseError     = -32700
	errCodeInvalidRequest = -32600
	errCodeMethodNotFound = -32601
	errCodeInvalidParams  = -32602
	errCodeInternalError  = -32603
	errCodeServerNotInit  = -32002
)

// Transport reads and writes Content-Length framed JSON-RPC messages.
type transport struct {
	r   *bufio.Reader
	w   *bufio.Writer
	wmu sync.Mutex
}

func newTransport(r io.Reader, w io.Writer) *transport {
	return &transport{
		r: bufio.NewReaderSize(r, 64*1024),
		w: bufio.NewWriterSize(w, 64*1024),
	}
}

func (t *transport) read() ([]byte, error) {
	contentLen := -1
	for {
		line, err := t.r.ReadString('\n')
		if err != nil {
			return nil, err
		}
		line = strings.TrimRight(line, "\r\n")
		if line == "" {
			break
		}
		if k, v, ok := strings.Cut(line, ":"); ok {
			if strings.EqualFold(strings.TrimSpace(k), "Content-Length") {
				n, err := strconv.Atoi(strings.TrimSpace(v))
				if err != nil || n < 0 {
					return nil, fmt.Errorf("invalid Content-Length: %q", v)
				}
				contentLen = n
			}
		}
	}
	if contentLen < 0 {
		return nil, fmt.Errorf("missing Content-Length header")
	}
	body := make([]byte, contentLen)
	if _, err := io.ReadFull(t.r, body); err != nil {
		return nil, err
	}
	return body, nil
}

func (t *transport) write(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	t.wmu.Lock()
	defer t.wmu.Unlock()
	if _, err := fmt.Fprintf(t.w, "Content-Length: %d\r\n\r\n", len(b)); err != nil {
		return err
	}
	if _, err := t.w.Write(b); err != nil {
		return err
	}
	return t.w.Flush()
}

// URI helpers.

func pathToURI(p string) string {
	abs, err := filepath.Abs(p)
	if err == nil {
		p = abs
	}
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(p)}
	return u.String()
}

func uriToPath(raw string) string {
	if raw == "" {
		return ""
	}
	if !strings.HasPrefix(raw, "file://") {
		return raw
	}
	u, err := url.Parse(raw)
	if err != nil {
		return strings.TrimPrefix(raw, "file://")
	}
	return filepath.FromSlash(u.Path)
}

// LSP 3.17 data structures.

type Position struct {
	Line      int `json:"line"`
	Character int `json:"character"`
}

type Range struct {
	Start Position `json:"start"`
	End   Position `json:"end"`
}

type Location struct {
	URI   string `json:"uri"`
	Range Range  `json:"range"`
}

type LocationLink struct {
	OriginSelectionRange *Range `json:"originSelectionRange,omitempty"`
	TargetURI            string `json:"targetUri"`
	TargetRange          Range  `json:"targetRange"`
	TargetSelectionRange Range  `json:"targetSelectionRange"`
}

type TextDocumentIdentifier struct {
	URI string `json:"uri"`
}

type TextDocumentItem struct {
	URI        string `json:"uri"`
	LanguageID string `json:"languageId"`
	Version    int    `json:"version"`
	Text       string `json:"text"`
}

type TextDocumentPositionParams struct {
	TextDocument TextDocumentIdentifier `json:"textDocument"`
	Position     Position               `json:"position"`
}

type ReferenceContext struct {
	IncludeDeclaration bool `json:"includeDeclaration"`
}

type ReferenceParams struct {
	TextDocument TextDocumentIdentifier `json:"textDocument"`
	Position     Position               `json:"position"`
	Context      ReferenceContext       `json:"context"`
}

type MarkupContent struct {
	Kind  string `json:"kind"`
	Value string `json:"value"`
}

type Hover struct {
	Contents MarkupContent `json:"contents"`
	Range    *Range        `json:"range,omitempty"`
}

type DocumentSymbol struct {
	Name           string           `json:"name"`
	Detail         string           `json:"detail,omitempty"`
	Kind           int              `json:"kind"`
	Range          Range            `json:"range"`
	SelectionRange Range            `json:"selectionRange"`
	Children       []DocumentSymbol `json:"children,omitempty"`
}

type SymbolInformation struct {
	Name          string   `json:"name"`
	Kind          int      `json:"kind"`
	Location      Location `json:"location"`
	ContainerName string   `json:"containerName,omitempty"`
}

type DocumentHighlight struct {
	Range Range `json:"range"`
	Kind  int   `json:"kind,omitempty"`
}

type HierarchyItemData struct {
	Kind string `json:"kind"`
	ID   uint32 `json:"id"`
}

type CallHierarchyItem struct {
	Name           string            `json:"name"`
	Kind           int               `json:"kind"`
	Detail         string            `json:"detail,omitempty"`
	URI            string            `json:"uri"`
	Range          Range             `json:"range"`
	SelectionRange Range             `json:"selectionRange"`
	Data           HierarchyItemData `json:"data"`
}

type CallHierarchyIncomingCall struct {
	From       CallHierarchyItem `json:"from"`
	FromRanges []Range           `json:"fromRanges"`
}

type CallHierarchyOutgoingCall struct {
	To         CallHierarchyItem `json:"to"`
	FromRanges []Range           `json:"fromRanges"`
}

type TypeHierarchyItem struct {
	Name           string            `json:"name"`
	Kind           int               `json:"kind"`
	Detail         string            `json:"detail,omitempty"`
	URI            string            `json:"uri"`
	Range          Range             `json:"range"`
	SelectionRange Range             `json:"selectionRange"`
	Data           HierarchyItemData `json:"data"`
}

type InlayHint struct {
	Position     Position `json:"position"`
	Label        string   `json:"label"`
	Kind         int      `json:"kind,omitempty"`
	Tooltip      string   `json:"tooltip,omitempty"`
	PaddingLeft  bool     `json:"paddingLeft,omitempty"`
	PaddingRight bool     `json:"paddingRight,omitempty"`
}

type Command struct {
	Title     string `json:"title"`
	Command   string `json:"command"`
	Arguments []any  `json:"arguments,omitempty"`
}

type CodeLens struct {
	Range   Range    `json:"range"`
	Command *Command `json:"command,omitempty"`
}

type CodeAction struct {
	Title   string   `json:"title"`
	Kind    string   `json:"kind,omitempty"`
	Command *Command `json:"command,omitempty"`
}

type Diagnostic struct {
	Range    Range  `json:"range"`
	Severity int    `json:"severity,omitempty"`
	Code     string `json:"code,omitempty"`
	Source   string `json:"source,omitempty"`
	Message  string `json:"message"`
}

func toRange(r server.U16Range) Range {
	return Range{
		Start: Position{Line: r.Start.Line, Character: r.Start.Char},
		End:   Position{Line: r.End.Line, Character: r.End.Char},
	}
}

func toLocationLink(l server.LSPLoc) LocationLink {
	ll := LocationLink{
		TargetURI:            pathToURI(l.File),
		TargetRange:          toRange(l.Range),
		TargetSelectionRange: toRange(l.SelectionRange),
	}
	if l.OriginRange != nil {
		r := toRange(*l.OriginRange)
		ll.OriginSelectionRange = &r
	}
	return ll
}

func toLocation(l server.LSPLoc) Location {
	return Location{
		URI:   pathToURI(l.File),
		Range: toRange(l.Range),
	}
}

func toDocSymbol(d server.LSPDocSymbol) DocumentSymbol {
	ds := DocumentSymbol{
		Name:           d.Name,
		Detail:         d.Detail,
		Kind:           d.Kind,
		Range:          toRange(d.Range),
		SelectionRange: toRange(d.SelectionRange),
	}
	if len(d.Children) > 0 {
		ds.Children = make([]DocumentSymbol, len(d.Children))
		for i, ch := range d.Children {
			ds.Children[i] = toDocSymbol(ch)
		}
	}
	return ds
}

func toCallItem(it server.LSPHierarchyItem) CallHierarchyItem {
	return CallHierarchyItem{
		Name:           it.Name,
		Kind:           it.Kind,
		Detail:         it.Detail,
		URI:            pathToURI(it.File),
		Range:          toRange(it.Range),
		SelectionRange: toRange(it.SelectionRange),
		Data:           HierarchyItemData{Kind: it.MemberKind, ID: it.MemberID},
	}
}

func toTypeItem(it server.LSPHierarchyItem) TypeHierarchyItem {
	return TypeHierarchyItem{
		Name:           it.Name,
		Kind:           it.Kind,
		Detail:         it.Detail,
		URI:            pathToURI(it.File),
		Range:          toRange(it.Range),
		SelectionRange: toRange(it.SelectionRange),
		Data:           HierarchyItemData{Kind: it.MemberKind, ID: it.MemberID},
	}
}
