package agent

import (
	"bufio"
	"crypto/tls"
	"errors"
	"fmt"
	"log"
	"math/rand"
	"net"
	"os"
	"os/user"
	"runtime"
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

const (
	// Version of the Go agent.
	Version = "0.3.0"
	// ProtocolVersion spoken with the console.
	ProtocolVersion = 1
	// IdleTimeout: the console pings every 20 s, so 60 s of silence means a dead connection.
	IdleTimeout = 60 * time.Second
)

// Debug enables verbose logging.
var Debug bool

func debugf(format string, args ...any) {
	if Debug {
		log.Printf("DEBUG "+format, args...)
	}
}

// Handler answers a request; returning a *DeniedError sends code "denied".
type Handler func(s *Session, params M, payload []byte) (M, []byte, error)

// NtfHandler handles a notification (no reply).
type NtfHandler func(s *Session, params M, payload []byte) error

// DeniedError is reported to the console with code "denied".
type DeniedError struct{ Msg string }

func (e *DeniedError) Error() string { return e.Msg }

func denied(format string, args ...any) error { return &DeniedError{Msg: fmt.Sprintf(format, args...)} }

// Resource is something owned by a connection (shell, screen session...) closed on disconnect.
type Resource interface{ Close() }

// Session is the state of one authenticated connection to the console.
type Session struct {
	agent     *Agent
	w         *FrameWriter
	closed    atomic.Bool
	mu        sync.Mutex
	resources map[string]Resource
	consentMu sync.Mutex
	granted   map[string]bool
}

// SendEvent sends an "evt" frame.
func (s *Session) SendEvent(event string, data M, payload []byte) error {
	if s.closed.Load() {
		return errors.New("session closed")
	}
	if data == nil {
		data = M{}
	}
	return s.w.Send(M{"t": "evt", "event": event, "data": data}, payload)
}

func (s *Session) addResource(key string, r Resource) {
	s.mu.Lock()
	s.resources[key] = r
	s.mu.Unlock()
}

func (s *Session) getResource(key string) Resource {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.resources[key]
}

func (s *Session) popResource(key string) Resource {
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.resources[key]
	delete(s.resources, key)
	return r
}

func (s *Session) cleanup() {
	s.closed.Store(true)
	s.mu.Lock()
	res := s.resources
	s.resources = map[string]Resource{}
	s.mu.Unlock()
	for _, r := range res {
		r.Close()
	}
}

// Require checks policy (+ interactive consent) for a feature.
func (s *Session) Require(feature, operator string) error {
	pol := s.agent.Config.Policy
	allowed := map[string]bool{
		"processes": pol.AllowProcesses, "files": pol.AllowFiles, "shell": pol.AllowShell,
		"view": pol.AllowView, "control": pol.AllowControl,
	}[feature]
	if !allowed {
		return denied("'%s' is disabled by this computer's policy", feature)
	}
	if contains(pol.ConsentFor, feature) {
		// Files/processes/shell: ask once per connection. Screen: every session.
		s.consentMu.Lock()
		defer s.consentMu.Unlock()
		if !s.granted[feature] {
			if err := s.ask(feature, operator); err != nil {
				return err
			}
			if feature != "view" && feature != "control" {
				s.granted[feature] = true
			}
		}
	}
	if pol.NotifyUser && (feature == "view" || feature == "control" || feature == "shell") {
		Notify("RemoteCare", fmt.Sprintf("%s started a remote %s session.", operator, feature))
	}
	return nil
}

func (s *Session) ask(feature, operator string) error {
	pol := s.agent.Config.Policy
	what := map[string]string{
		"view": "VIEW your screen", "control": "VIEW AND CONTROL your screen",
		"shell": "open a command shell on", "files": "access the files of",
		"processes": "manage the processes of",
	}[feature]
	msg := fmt.Sprintf("%s is requesting to %s this computer.\n\nDo you allow it?", operator, what)
	timeout := pol.ConsentTimeout
	if timeout <= 0 {
		timeout = 30
	}
	answer, couldAsk := AskConsent("RemoteCare - remote support request", msg, timeout)
	if !couldAsk {
		answer = pol.ConsentFallback == "allow"
	}
	if !answer {
		return denied("the user at the remote computer denied '%s' access", feature)
	}
	return nil
}

func contains(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func operatorOf(p M) string { return pStr(p, "operator", "administrator") }

// Agent is the auto-reconnecting RemoteCare agent.
type Agent struct {
	Config        *Config
	handlers      map[string]Handler
	notifications map[string]NtfHandler
	capabilities  map[string]bool
	stop          chan struct{}
	stopOnce      sync.Once
	connMu        sync.Mutex
	conn          net.Conn
	procs         *procTracker
}

// New creates an agent and registers every feature handler.
func New(cfg *Config) *Agent {
	a := &Agent{
		Config:        cfg,
		handlers:      map[string]Handler{},
		notifications: map[string]NtfHandler{},
		capabilities:  map[string]bool{},
		stop:          make(chan struct{}),
		procs:         newProcTracker(),
	}
	registerSystem(a)
	registerProcesses(a)
	registerFiles(a)
	registerShell(a)
	registerScreen(a)
	return a
}

// Method registers a request handler (and optionally advertises a capability).
func (a *Agent) Method(name, capability string, h Handler) {
	a.handlers[name] = h
	if capability != "" {
		a.capabilities[capability] = true
	}
}

// Notification registers a notification handler.
func (a *Agent) Notification(name string, h NtfHandler) { a.notifications[name] = h }

// Stop makes RunForever return.
func (a *Agent) Stop() {
	a.stopOnce.Do(func() {
		close(a.stop)
		a.connMu.Lock()
		if a.conn != nil {
			_ = a.conn.Close()
		}
		a.connMu.Unlock()
	})
}

func (a *Agent) stopped() bool {
	select {
	case <-a.stop:
		return true
	default:
		return false
	}
}

// RunForever connects, serves, and reconnects with exponential backoff until Stop().
func (a *Agent) RunForever() {
	delay := a.Config.ReconnectMin
	if delay <= 0 {
		delay = 2
	}
	maxDelay := a.Config.ReconnectMax
	if maxDelay <= 0 {
		maxDelay = 60
	}
	for !a.stopped() {
		connected, err := a.connectOnce()
		if connected {
			delay = a.Config.ReconnectMin
		}
		if err != nil && !a.stopped() {
			if errors.Is(err, ErrPinMismatch) {
				log.Printf("ERROR %v", err)
			} else {
				log.Printf("connection problem: %v", err)
			}
		}
		if a.stopped() {
			break
		}
		wait := time.Duration(delay * (0.8 + rand.Float64()*0.4) * float64(time.Second))
		log.Printf("reconnecting in %.1fs", wait.Seconds())
		select {
		case <-a.stop:
			return
		case <-time.After(wait):
		}
		delay *= 2
		if delay > maxDelay {
			delay = maxDelay
		}
	}
}

func osName() string {
	switch runtime.GOOS {
	case "windows":
		return "Windows"
	case "darwin":
		return "macOS"
	case "linux":
		return "Linux"
	}
	return runtime.GOOS
}

func machineArch() string {
	switch runtime.GOARCH {
	case "amd64":
		if runtime.GOOS == "windows" {
			return "AMD64"
		}
		return "x86_64"
	case "arm64":
		if runtime.GOOS == "linux" {
			return "aarch64"
		}
		return "arm64"
	case "386":
		return "x86"
	}
	return runtime.GOARCH
}

func currentUser() string {
	if u, err := user.Current(); err == nil {
		return u.Username
	}
	return os.Getenv("USER") + os.Getenv("USERNAME")
}

func (a *Agent) info() M {
	caps := make([]string, 0, len(a.capabilities))
	for c := range a.capabilities {
		caps = append(caps, c)
	}
	sort.Strings(caps)
	host, _ := os.Hostname()
	name := a.Config.Name
	if name == "" {
		name = host
	}
	consent := a.Config.Policy.ConsentFor
	if consent == nil {
		consent = []string{}
	}
	pol := a.Config.Policy
	return M{
		"name": name, "group": a.Config.Group, "hostname": host,
		"os": osName(), "os_version": osVersionString(), "arch": machineArch(),
		"user": currentUser(), "agent_version": Version, "agent_platform": "go-desktop",
		"protocol": ProtocolVersion, "capabilities": caps,
		"policy": M{
			"processes": pol.AllowProcesses, "files": pol.AllowFiles, "shell": pol.AllowShell,
			"view": pol.AllowView, "control": pol.AllowControl, "consent_for": consent,
		},
	}
}

func (a *Agent) connectOnce() (bool, error) {
	host, port := a.Config.HostPort()
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	log.Printf("connecting to %s", addr)
	dialer := &net.Dialer{Timeout: 20 * time.Second, KeepAlive: 30 * time.Second}
	conn, err := tls.DialWithDialer(dialer, "tcp", addr, PinnedTLSConfig(a.Config.Fingerprint, host))
	if err != nil {
		return false, err
	}
	a.connMu.Lock()
	a.conn = conn
	a.connMu.Unlock()
	defer func() {
		_ = conn.Close()
		a.connMu.Lock()
		a.conn = nil
		a.connMu.Unlock()
	}()
	if a.stopped() {
		return false, nil
	}
	r := bufio.NewReaderSize(conn, 256*1024)
	w := NewFrameWriter(conn)

	_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
	f, err := ReadFrame(r)
	if err != nil {
		return false, err
	}
	if pStr(f.Header, "t", "") != "challenge" {
		return false, errors.New("expected challenge")
	}
	nonce := pStr(f.Header, "nonce", "")
	id := a.Config.AgentID
	hello := M{"t": "hello", "agent_id": id, "hmac": AuthHMAC(a.Config.Secret, nonce, id), "info": a.info()}
	if tok := a.Config.LoadToken(); tok != "" {
		hello["token_proof"] = AuthHMAC(tok, nonce, id)
	}
	if err := w.Send(hello, nil); err != nil {
		return false, err
	}
	f, err = ReadFrame(r)
	if err != nil {
		return false, err
	}
	if pStr(f.Header, "t", "") != "welcome" {
		return false, fmt.Errorf("console rejected agent: %v", f.Header["reason"])
	}
	if tok := pStr(f.Header, "token", ""); tok != "" {
		if err := a.Config.SaveToken(tok); err != nil {
			log.Printf("cannot save identity token: %v", err)
		}
	}
	log.Printf("connected and authenticated")
	s := &Session{agent: a, w: w, resources: map[string]Resource{}, granted: map[string]bool{}}
	defer s.cleanup()
	return true, a.serve(s, conn, r)
}

func (a *Agent) serve(s *Session, conn net.Conn, r *bufio.Reader) error {
	done := make(chan struct{})
	defer close(done)
	go a.statusLoop(s, done)
	for {
		_ = conn.SetReadDeadline(time.Now().Add(IdleTimeout))
		f, err := ReadFrame(r)
		if err != nil {
			if a.stopped() {
				return nil
			}
			var ne net.Error
			if errors.As(err, &ne) && ne.Timeout() {
				return fmt.Errorf("no data from the console for %s - reconnecting", IdleTimeout)
			}
			return err
		}
		switch pStr(f.Header, "t", "") {
		case "req":
			go a.handleRequest(s, f)
		case "ntf":
			method := pStr(f.Header, "method", "")
			if h, ok := a.notifications[method]; ok {
				params, _ := f.Header["params"].(M)
				if params == nil {
					params = M{}
				}
				if err := h(s, params, f.Payload); err != nil {
					debugf("notification %s failed: %v", method, err)
				}
			}
		case "ping":
			_ = s.w.Send(M{"t": "pong"}, nil)
		}
	}
}

func (a *Agent) handleRequest(s *Session, f *Frame) {
	id := f.Header["id"]
	method := pStr(f.Header, "method", "")
	params, _ := f.Header["params"].(M)
	if params == nil {
		params = M{}
	}
	resp := M{"t": "res", "id": id}
	var out []byte
	func() {
		defer func() {
			if rec := recover(); rec != nil {
				resp["ok"] = false
				resp["error"] = fmt.Sprintf("internal error: %v", rec)
			}
		}()
		h, ok := a.handlers[method]
		if !ok {
			resp["ok"], resp["error"] = false, fmt.Sprintf("unknown method '%s'", method)
			return
		}
		result, payload, err := h(s, params, f.Payload)
		if err != nil {
			resp["ok"], resp["error"] = false, err.Error()
			var de *DeniedError
			if errors.As(err, &de) {
				resp["code"] = "denied"
			}
			debugf("request %s failed: %v", method, err)
			return
		}
		if result == nil {
			result = M{}
		}
		resp["ok"], resp["result"] = true, result
		out = payload
	}()
	_ = s.w.Send(resp, out)
}

func (a *Agent) statusLoop(s *Session, done chan struct{}) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		if err := s.SendEvent("status", quickStatus(), nil); err != nil {
			return
		}
		select {
		case <-done:
			return
		case <-t.C:
		}
	}
}
