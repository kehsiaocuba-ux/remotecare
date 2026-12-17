package agent

// RemoteCare wire protocol (see docs/PROTOCOL.md):
//
//	u32 header_len | u32 payload_len | JSON header | payload     (big-endian)

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
)

const (
	maxHeader  = 4 * 1024 * 1024
	maxPayload = 64 * 1024 * 1024
)

// M is a JSON object.
type M = map[string]any

// Frame is one protocol message.
type Frame struct {
	Header  M
	Payload []byte
}

// ReadFrame reads one frame from r.
func ReadFrame(r io.Reader) (*Frame, error) {
	var hdr [8]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	hlen := binary.BigEndian.Uint32(hdr[0:4])
	plen := binary.BigEndian.Uint32(hdr[4:8])
	if hlen == 0 || hlen > maxHeader || plen > maxPayload {
		return nil, fmt.Errorf("invalid frame sizes (%d, %d)", hlen, plen)
	}
	hb := make([]byte, hlen)
	if _, err := io.ReadFull(r, hb); err != nil {
		return nil, err
	}
	var h M
	if err := json.Unmarshal(hb, &h); err != nil {
		return nil, fmt.Errorf("malformed header: %w", err)
	}
	if _, ok := h["t"]; !ok {
		return nil, errors.New("malformed header: no type")
	}
	var p []byte
	if plen > 0 {
		p = make([]byte, plen)
		if _, err := io.ReadFull(r, p); err != nil {
			return nil, err
		}
	}
	return &Frame{Header: h, Payload: p}, nil
}

// EncodeFrame serialises a frame.
func EncodeFrame(header M, payload []byte) ([]byte, error) {
	hb, err := json.Marshal(header)
	if err != nil {
		return nil, err
	}
	if len(hb) > maxHeader || len(payload) > maxPayload {
		return nil, errors.New("frame too large")
	}
	out := make([]byte, 8, 8+len(hb)+len(payload))
	binary.BigEndian.PutUint32(out[0:4], uint32(len(hb)))
	binary.BigEndian.PutUint32(out[4:8], uint32(len(payload)))
	out = append(out, hb...)
	out = append(out, payload...)
	return out, nil
}

// FrameWriter serialises concurrent writers onto one stream.
type FrameWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func NewFrameWriter(w io.Writer) *FrameWriter { return &FrameWriter{w: w} }

func (fw *FrameWriter) Send(header M, payload []byte) error {
	data, err := EncodeFrame(header, payload)
	if err != nil {
		return err
	}
	fw.mu.Lock()
	defer fw.mu.Unlock()
	_, err = fw.w.Write(data)
	return err
}

// ---- helpers to read loosely typed JSON params -----------------------------

func pStr(p M, k, def string) string {
	if v, ok := p[k].(string); ok {
		return v
	}
	return def
}

func pInt(p M, k string, def int64) int64 {
	switch v := p[k].(type) {
	case float64:
		return int64(v)
	case int64:
		return v
	case int:
		return int64(v)
	case json.Number:
		if i, err := v.Int64(); err == nil {
			return i
		}
	}
	return def
}

func pFloat(p M, k string, def float64) float64 {
	switch v := p[k].(type) {
	case float64:
		return v
	case int64:
		return float64(v)
	case int:
		return float64(v)
	}
	return def
}

func pBool(p M, k string) bool {
	v, _ := p[k].(bool)
	return v
}

func pHas(p M, k string) bool {
	v, ok := p[k]
	return ok && v != nil
}
