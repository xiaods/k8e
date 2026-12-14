package e2b

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"

	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// fakeGateway is an in-memory Gateway for tests, modeling the k8e gateway's
// session semantics: sessions created with a session_id, exec answers from a
// canned map, files in a map, an exec-stream reader from a canned chunk list.
type fakeGateway struct {
	mu        sync.Mutex
	sessions  map[string]*pb.GetSessionResponse
	files     map[string]string
	execOut   map[string]*pb.ExecResponse
	streams   map[string][]*pb.ExecStreamResponse
	gated     []gatedEntry
	destroyed []string
	created   []*pb.CreateSessionRequest
	readPaths []string
	writeLog  []string

	// templates are the template references the fake gateway resolves
	// (KIP-31 M0): a request carrying an unknown Template is rejected with
	// codes.NotFound, mirroring the real gateway. Runtime-class requests are
	// unaffected.
	templates map[string]bool

	// templateAliases maps alias spellings to the CRD name the gateway
	// resolver records on the session (KIP-31 §3): an e2b-alias need not
	// normalize to the CRD name it points at.
	templateAliases map[string]string

	// createErr, when set, is returned by CreateSession (capacity tests).
	createErr error
	// destroyErr, when set, is returned by DestroySession (conflict tests).
	destroyErr error
	// pauseErr, when set, is returned by PauseSession (ephemeral refusal).
	pauseErr error
	// getErr, when set, is returned by GetSession for the named sandbox.
	getErrs map[string]error
	paused  []string
	resumed []string

	// exposed records KIP-24 expose registrations per session (ports).
	exposed map[string][]int32

	// lastExec records the most recent ExecStream request (language-layer
	// wiring assertions).
	lastExec *pb.ExecRequest

	// term records KIP-19 terminal RPCs for pty.* compat tests.
	term *terminalRows
	// hangTerminals makes unseeded TerminalStream calls hang forever (no
	// frames) so a pty.create stays alive across sendInput/resize/kill
	// tests, mirroring a long-running bash session.
	hangTerminals bool
}

func newFakeGateway() *fakeGateway {
	return &fakeGateway{
		sessions:  map[string]*pb.GetSessionResponse{},
		files:     map[string]string{},
		exposed:   map[string][]int32{},
		execOut:   map[string]*pb.ExecResponse{},
		streams:   map[string][]*pb.ExecStreamResponse{},
		getErrs:   map[string]error{},
		templates: map[string]bool{},
	}
}

func (f *fakeGateway) CreateSession(ctx context.Context, req *pb.CreateSessionRequest) (*pb.CreateSessionResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.createErr != nil {
		return nil, f.createErr
	}
	// KIP-31 M0: the gateway resolves the template reference. An unknown one
	// is NotFound in the shared dialect ("template 'x' not found"). An alias
	// spelling resolves to the CRD name the session records.
	resolvedTemplate := req.GetTemplate()
	if resolvedTemplate != "" {
		if crdName, aliased := f.templateAliases[resolvedTemplate]; aliased {
			resolvedTemplate = crdName
		} else if _, known := f.templates[resolvedTemplate]; !known {
			return nil, status.Errorf(codes.NotFound, "template '%s' not found", req.GetTemplate())
		}
	}
	id := req.SessionId
	if id == "" {
		id = "sess-1"
	}
	f.sessions[id] = &pb.GetSessionResponse{
		SessionId:    id,
		Phase:        "Active",
		RuntimeClass: req.RuntimeClass,
		PodIp:        "10.0.0.1",
		TenantId:     req.TenantId,
		Template:     resolvedTemplate,
	}
	f.created = append(f.created, req)
	return &pb.CreateSessionResponse{SessionId: id}, nil
}

func (f *fakeGateway) GetSession(ctx context.Context, req *pb.GetSessionRequest) (*pb.GetSessionResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err, ok := f.getErrs[req.SessionId]; ok {
		return nil, err
	}
	s, ok := f.sessions[req.SessionId]
	if !ok {
		return nil, errors.New("session not found")
	}
	return s, nil
}

func (f *fakeGateway) ListSessions(ctx context.Context, req *pb.ListSessionsRequest) (*pb.ListSessionsResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []*pb.GetSessionResponse
	for _, s := range f.sessions {
		if req.Phase == "all" || s.Phase == req.Phase || req.Phase == "" {
			out = append(out, s)
		}
	}
	return &pb.ListSessionsResponse{Sessions: out}, nil
}

func (f *fakeGateway) DestroySession(ctx context.Context, req *pb.DestroySessionRequest) (*pb.DestroySessionResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.destroyErr != nil {
		return nil, f.destroyErr
	}
	if _, ok := f.sessions[req.SessionId]; !ok {
		return nil, errors.New("session not found")
	}
	delete(f.sessions, req.SessionId)
	f.destroyed = append(f.destroyed, req.SessionId)
	return &pb.DestroySessionResponse{Ok: true}, nil
}

func (f *fakeGateway) Exec(ctx context.Context, req *pb.ExecRequest) (*pb.ExecResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if out, ok := f.execOut[req.Command]; ok {
		return out, nil
	}
	return &pb.ExecResponse{Stdout: "", Stderr: "", ExitCode: 0}, nil
}

func (f *fakeGateway) ExecStream(ctx context.Context, req *pb.ExecRequest) (ExecStreamReader, error) {
	f.mu.Lock()
	f.lastExec = req
	var chunks []*pb.ExecStreamResponse
	for key, c := range f.streams {
		if strings.Contains(req.Command, key) {
			chunks = c
			break
		}
	}
	for _, g := range f.gated {
		if strings.Contains(req.Command, g.match) {
			f.mu.Unlock()
			return g.stream, nil
		}
	}
	f.mu.Unlock()
	return &fakeStream{chunks: chunks}, nil
}

func (f *fakeGateway) WriteFile(ctx context.Context, req *pb.WriteFileRequest) (*pb.WriteFileResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	// Mirror sandboxd's /files/write: encoding="base64" carries a
	// binary-safe payload that must be decoded before it lands on disk.
	content := req.Content
	if req.Encoding == "base64" {
		decoded, err := base64.StdEncoding.DecodeString(content)
		if err != nil {
			return nil, errors.New("invalid base64")
		}
		content = string(decoded)
	}
	f.files[req.Path] = content
	f.writeLog = append(f.writeLog, req.Path)
	return &pb.WriteFileResponse{Ok: true}, nil
}

func (f *fakeGateway) ReadFile(ctx context.Context, req *pb.ReadFileRequest) (*pb.ReadFileResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.readPaths = append(f.readPaths, req.Path)
	content, ok := f.files[req.Path]
	if !ok {
		return nil, errors.New("file not found")
	}
	return &pb.ReadFileResponse{Content: content}, nil
}

func (f *fakeGateway) PauseSession(ctx context.Context, req *pb.PauseSessionRequest) (*pb.PauseSessionResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.pauseErr != nil {
		return nil, f.pauseErr
	}
	s, ok := f.sessions[req.SessionId]
	if !ok {
		return nil, errors.New("session not found")
	}
	s.Phase = "Paused"
	f.paused = append(f.paused, req.SessionId)
	return &pb.PauseSessionResponse{Ok: true}, nil
}

func (f *fakeGateway) ResumeSession(ctx context.Context, req *pb.ResumeSessionRequest) (*pb.ResumeSessionResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	s, ok := f.sessions[req.SessionId]
	if !ok {
		return nil, errors.New("session not found")
	}
	s.Phase = "Active"
	f.resumed = append(f.resumed, req.SessionId)
	return &pb.ResumeSessionResponse{Ok: true}, nil
}

func (f *fakeGateway) ListFiles(ctx context.Context, req *pb.ListFilesRequest) (*pb.ListFilesResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []*pb.FileEntry
	for path := range f.files {
		out = append(out, &pb.FileEntry{Path: path, Modified: 0})
	}
	return &pb.ListFilesResponse{Files: out}, nil
}

// --- KIP-19 terminal primitive fakes ---------------------------------------

// terminalRows records terminal RPCs for pty.* compat tests.
type terminalRows struct {
	created   []*pb.CreateTerminalRequest
	writes    []*pb.TerminalWriteRequest
	resizes   []*pb.TerminalResizeRequest
	signals   []*pb.TerminalSignalRequest
	destroyed []string
	streams   map[string][]*pb.TerminalStreamResponse
}

// The terminal fake is written by the server's own goroutines (a pty.create
// whose process exits destroys the terminal in the background) and read by
// the test goroutine. Reading the rows directly is a data race, so every read
// goes through these snapshot accessors, which copy under the gateway's lock.

// terminalCreated returns the CreateTerminal requests recorded so far.
func (f *fakeGateway) terminalCreated() []*pb.CreateTerminalRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil
	}
	return append([]*pb.CreateTerminalRequest(nil), f.term.created...)
}

// terminalWrites returns the TerminalWrite requests recorded so far.
func (f *fakeGateway) terminalWrites() []*pb.TerminalWriteRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil
	}
	return append([]*pb.TerminalWriteRequest(nil), f.term.writes...)
}

// terminalResizes returns the TerminalResize requests recorded so far.
func (f *fakeGateway) terminalResizes() []*pb.TerminalResizeRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil
	}
	return append([]*pb.TerminalResizeRequest(nil), f.term.resizes...)
}

// terminalSignals returns the TerminalSignal requests recorded so far.
func (f *fakeGateway) terminalSignals() []*pb.TerminalSignalRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil
	}
	return append([]*pb.TerminalSignalRequest(nil), f.term.signals...)
}

// terminalDestroyed returns the terminal ids destroyed so far.
func (f *fakeGateway) terminalDestroyed() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil
	}
	return append([]string(nil), f.term.destroyed...)
}

func (f *fakeGateway) CreateTerminal(ctx context.Context, req *pb.CreateTerminalRequest) (*pb.CreateTerminalResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		f.term = &terminalRows{streams: map[string][]*pb.TerminalStreamResponse{}}
	}
	id := req.SessionId + "/t" + strconv.Itoa(len(f.term.created)+1)
	f.term.created = append(f.term.created, req)
	return &pb.CreateTerminalResponse{TerminalId: id, Pid: int32(5000 + len(f.term.created))}, nil
}

func (f *fakeGateway) TerminalStream(ctx context.Context, req *pb.TerminalStreamRequest) (TerminalStreamReader, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil, errors.New("no terminal")
	}
	chunks := f.term.streams[req.TerminalId]
	if len(chunks) == 0 && f.hangTerminals {
		return &hangingTermStream{}, nil
	}
	// Default frames when a test did not seed a stream: one output chunk
	// then a clean exit, so pty.create/connect paths have a deterministic
	// stream to drain.
	if len(chunks) == 0 {
		chunks = []*pb.TerminalStreamResponse{
			{Frame: &pb.TerminalStreamResponse_Data{Data: []byte("hello tty")}},
			{Frame: &pb.TerminalStreamResponse_Exit{Exit: &pb.TerminalExit{ExitCode: 0}}},
		}
	}
	return &fakeTermStream{chunks: chunks}, nil
}

// hangingTermStream blocks forever — a terminal whose process is still
// running (no exit frame yet).
type hangingTermStream struct{}

func (h *hangingTermStream) Recv() (*pb.TerminalStreamResponse, error) {
	<-make(chan struct{})
	return nil, nil
}

func (f *fakeGateway) TerminalWrite(ctx context.Context, req *pb.TerminalWriteRequest) (*pb.TerminalWriteResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil, errors.New("no terminal")
	}
	f.term.writes = append(f.term.writes, req)
	return &pb.TerminalWriteResponse{Ok: true}, nil
}

func (f *fakeGateway) TerminalResize(ctx context.Context, req *pb.TerminalResizeRequest) (*pb.TerminalResizeResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil, errors.New("no terminal")
	}
	f.term.resizes = append(f.term.resizes, req)
	return &pb.TerminalResizeResponse{Ok: true}, nil
}

func (f *fakeGateway) TerminalSignal(ctx context.Context, req *pb.TerminalSignalRequest) (*pb.TerminalSignalResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.term == nil {
		return nil, errors.New("no terminal")
	}
	f.term.signals = append(f.term.signals, req)
	return &pb.TerminalSignalResponse{ProcessGroupId: 1}, nil
}

func (f *fakeGateway) TerminalDestroy(ctx context.Context, req *pb.TerminalDestroyRequest) (*pb.TerminalDestroyResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.term.destroyed = append(f.term.destroyed, req.TerminalId)
	return &pb.TerminalDestroyResponse{Ok: true}, nil
}

func (f *fakeGateway) ListExposed(ctx context.Context, req *pb.ListExposedRequest) (*pb.ListExposedResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	svcs := make([]*pb.ExposedService, 0, len(f.exposed[req.SessionId]))
	for _, p := range f.exposed[req.SessionId] {
		svcs = append(svcs, &pb.ExposedService{Port: p, Url: fmt.Sprintf("http://gw/k8e/expose/%s/%d/", req.SessionId, p)})
	}
	return &pb.ListExposedResponse{Services: svcs}, nil
}

// lastExecStream returns the most recent ExecStream request the gateway
// saw (nil when none) — the language-layer wiring assertions read it.
func (f *fakeGateway) lastExecStream() *pb.ExecRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.lastExec
}

// fakeTermStream yields canned terminal frames then EOF.
type fakeTermStream struct {
	chunks []*pb.TerminalStreamResponse
	i      int
}

func (f *fakeTermStream) Recv() (*pb.TerminalStreamResponse, error) {
	if f.i >= len(f.chunks) {
		return nil, errors.New("EOF")
	}
	c := f.chunks[f.i]
	f.i++
	return c, nil
}

// fakeStream yields canned chunks then EOF.
type fakeStream struct {
	chunks []*pb.ExecStreamResponse
	i      int
}

func (f *fakeStream) Recv() (*pb.ExecStreamResponse, error) {
	if f.i >= len(f.chunks) {
		return nil, errors.New("EOF")
	}
	c := f.chunks[f.i]
	f.i++
	return c, nil
}

// gatedEntry pairs a command match with a gated stream.
type gatedEntry struct {
	match  string
	stream *gatedStream
}

// gatedStream yields chunks; Recv blocks after blockAfter deliveries until
// release is closed, then drains the rest and EOF. Lets a test hold a
// process alive while asserting on its table record (the first chunk — the
// pid frame — must flow immediately so the server records the guest pid).
type gatedStream struct {
	release    chan struct{}
	chunks     []*pb.ExecStreamResponse
	blockAfter int
	i          int
}

func (g *gatedStream) Recv() (*pb.ExecStreamResponse, error) {
	if g.i == g.blockAfter {
		<-g.release
	}
	if g.i >= len(g.chunks) {
		return nil, errors.New("EOF")
	}
	c := g.chunks[g.i]
	g.i++
	return c, nil
}

// gatedExecStream makes the fake gateway stream the given chunks, holding
// the stream open until the returned release func is called. release is
// idempotent (safe for explicit calls plus defer).
func (f *fakeGateway) gatedExecStream(match string, chunks []*pb.ExecStreamResponse) func() {
	release := make(chan struct{})
	var once sync.Once
	f.mu.Lock()
	f.gated = append(f.gated, gatedEntry{match: match, stream: &gatedStream{release: release, chunks: chunks, blockAfter: 1}})
	f.mu.Unlock()
	return func() { once.Do(func() { close(release) }) }
}
