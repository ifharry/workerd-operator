package wrangler

import (
	"bufio"
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
)

const wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

// WebSocket opcodes (RFC 6455 section 5.2).
const (
	wsOpContinuation = 0x0
	wsOpText         = 0x1
	wsOpBinary       = 0x2
	wsOpClose        = 0x8
	wsOpPing         = 0x9
	wsOpPong         = 0xA
)

func isWebSocketUpgrade(r *http.Request) bool {
	return strings.EqualFold(r.Header.Get("Upgrade"), "websocket") &&
		strings.Contains(strings.ToLower(r.Header.Get("Connection")), "upgrade")
}

// HandleTailWebSocket upgrades the connection to WebSocket (subprotocol trace-v1)
// and streams TailEventMessage JSON frames for the tail session.
//
// CRITICAL WRANGLER COMPATIBILITY NOTE (docs/WRANGLER_API_SPEC.md section 3.6):
// On WebSocket open, Wrangler v4 sends `{"debug":false}` with `mask: false` (MASK=0).
// Standard strict RFC 6455 libraries reject unmasked client frames with protocol error 1002.
// This handler explicitly tolerates BOTH MASK=0 and MASK=1 client frames while replying
// to Wrangler's 10s Ping frames with standard RFC 6455 Pong frames.
func (h *Handler) HandleTailWebSocket(w http.ResponseWriter, r *http.Request, tailID string) {
	sess, err := h.store.GetTailSession(r.Context(), tailID)
	if err != nil {
		http.Error(w, "tail session not found", http.StatusNotFound)
		return
	}

	wsKey := strings.TrimSpace(r.Header.Get("Sec-WebSocket-Key"))
	if !isWebSocketUpgrade(r) || wsKey == "" {
		http.Error(w, "expected websocket upgrade", http.StatusBadRequest)
		return
	}

	hijacker, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "hijacking not supported", http.StatusInternalServerError)
		return
	}

	conn, rw, err := hijacker.Hijack()
	if err != nil {
		return
	}
	defer conn.Close()

	// Negotiate Sec-WebSocket-Protocol: trace-v1 if requested
	selectedProto := ""
	for _, proto := range strings.Split(r.Header.Get("Sec-WebSocket-Protocol"), ",") {
		if strings.TrimSpace(proto) == "trace-v1" {
			selectedProto = "trace-v1"
			break
		}
	}

	accept := computeWebSocketAccept(wsKey)
	var resp strings.Builder
	resp.WriteString("HTTP/1.1 101 Switching Protocols\r\n")
	resp.WriteString("Upgrade: websocket\r\n")
	resp.WriteString("Connection: Upgrade\r\n")
	resp.WriteString("Sec-WebSocket-Accept: " + accept + "\r\n")
	if selectedProto != "" {
		resp.WriteString("Sec-WebSocket-Protocol: " + selectedProto + "\r\n")
	}
	resp.WriteString("\r\n")

	if _, err := rw.WriteString(resp.String()); err != nil {
		return
	}
	if err := rw.Flush(); err != nil {
		return
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var writeMu sync.Mutex
	writeFrame := func(opcode byte, payload []byte) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
		if err := writeWSFrame(rw.Writer, opcode, payload); err != nil {
			return err
		}
		return rw.Writer.Flush()
	}

	// Reader goroutine: tolerates both MASK=0 (Wrangler!) and MASK=1 client frames.
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		defer cancel()
		for {
			opcode, payload, err := readWSFrameTolerant(rw.Reader)
			if err != nil {
				return
			}
			switch opcode {
			case wsOpPing:
				if err := writeFrame(wsOpPong, payload); err != nil {
					return
				}
			case wsOpPong:
				// Client pong, ignore
			case wsOpClose:
				_ = writeFrame(wsOpClose, payload)
				return
			case wsOpText, wsOpBinary:
				// Wrangler sends initial `{"debug":false}` unmasked; accept and continue.
				var ctrl map[string]any
				_ = json.Unmarshal(payload, &ctrl)
			}
		}
	}()

	// Merge event sources: local TailHub + Erlang RPC SSE stream (if configured).
	merged := make(chan json.RawMessage, 64)
	var wg sync.WaitGroup

	localCh := h.store.SubscribeLocalTail(ctx, sess.WorkerName)
	wg.Add(1)
	go func() {
		defer wg.Done()
		for ev := range localCh {
			select {
			case merged <- ev:
			case <-ctx.Done():
				return
			}
		}
	}()

	if h.rpc != nil && h.rpc.Configured() {
		if rpcCh, err := h.rpc.StreamTail(ctx, sess.WorkerName); err == nil {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for ev := range rpcCh {
					select {
					case merged <- ev:
					case <-ctx.Done():
						return
					}
				}
			}()
		}
	}

	go func() {
		wg.Wait()
		close(merged)
	}()

	// Stream TailEventMessage JSON frames to Wrangler until session expires or client closes.
	expiryTimer := time.NewTimer(time.Until(sess.ExpiresAt))
	defer expiryTimer.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-readDone:
			return
		case <-expiryTimer.C:
			_ = writeFrame(wsOpClose, nil)
			return
		case ev, ok := <-merged:
			if !ok {
				return
			}
			if !matchesTailFilters(ev, sess.Filters) {
				continue
			}
			if err := writeFrame(wsOpText, ev); err != nil {
				return
			}
		}
	}
}

func computeWebSocketAccept(key string) string {
	h := sha1.New()
	_, _ = h.Write([]byte(key + wsGUID))
	return base64.StdEncoding.EncodeToString(h.Sum(nil))
}

// readWSFrameTolerant reads a single (or fragmented) RFC 6455 WebSocket message
// while accepting BOTH MASK=0 and MASK=1 from the client.
func readWSFrameTolerant(r *bufio.Reader) (byte, []byte, error) {
	var msgOpcode byte
	var msgBuf []byte

	for {
		var hdr [2]byte
		if _, err := io.ReadFull(r, hdr[:]); err != nil {
			return 0, nil, err
		}
		fin := (hdr[0] & 0x80) != 0
		opcode := hdr[0] & 0x0F
		masked := (hdr[1] & 0x80) != 0
		payloadLen := uint64(hdr[1] & 0x7F)

		switch payloadLen {
		case 126:
			var ext [2]byte
			if _, err := io.ReadFull(r, ext[:]); err != nil {
				return 0, nil, err
			}
			payloadLen = uint64(binary.BigEndian.Uint16(ext[:]))
		case 127:
			var ext [8]byte
			if _, err := io.ReadFull(r, ext[:]); err != nil {
				return 0, nil, err
			}
			payloadLen = binary.BigEndian.Uint64(ext[:])
		}

		if payloadLen > 4*1024*1024 {
			return 0, nil, errors.New("websocket frame exceeds 4 MiB limit")
		}

		var maskKey [4]byte
		if masked {
			if _, err := io.ReadFull(r, maskKey[:]); err != nil {
				return 0, nil, err
			}
		}

		payload := make([]byte, payloadLen)
		if payloadLen > 0 {
			if _, err := io.ReadFull(r, payload); err != nil {
				return 0, nil, err
			}
			if masked {
				for i := range payload {
					payload[i] ^= maskKey[i%4]
				}
			}
		}

		// Control frames (Close/Ping/Pong) are never fragmented and may be interleaved.
		if opcode >= 0x8 {
			return opcode, payload, nil
		}

		if opcode != wsOpContinuation {
			msgOpcode = opcode
		}
		msgBuf = append(msgBuf, payload...)
		if fin {
			return msgOpcode, msgBuf, nil
		}
	}
}

// writeWSFrame writes an unmasked server-to-client RFC 6455 WebSocket frame.
func writeWSFrame(w io.Writer, opcode byte, payload []byte) error {
	var hdr [10]byte
	hdr[0] = 0x80 | (opcode & 0x0F) // FIN=1
	n := len(payload)
	var hdrLen int
	switch {
	case n < 126:
		hdr[1] = byte(n)
		hdrLen = 2
	case n <= 0xFFFF:
		hdr[1] = 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(n))
		hdrLen = 4
	default:
		hdr[1] = 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(n))
		hdrLen = 10
	}
	if _, err := w.Write(hdr[:hdrLen]); err != nil {
		return fmt.Errorf("write ws header: %w", err)
	}
	if n > 0 {
		if _, err := w.Write(payload); err != nil {
			return fmt.Errorf("write ws payload: %w", err)
		}
	}
	return nil
}

// matchesTailFilters applies basic Wrangler tail filters (outcome, method, query) if present.
func matchesTailFilters(raw json.RawMessage, filters []map[string]any) bool {
	if len(filters) == 0 {
		return true
	}
	var ev map[string]any
	if err := json.Unmarshal(raw, &ev); err != nil {
		return true
	}
	for _, f := range filters {
		if outcomes, ok := toStringSlice(f["outcome"]); ok && len(outcomes) > 0 {
			evOutcome, _ := ev["outcome"].(string)
			if !containsString(outcomes, evOutcome) {
				return false
			}
		}
		if methods, ok := toStringSlice(f["method"]); ok && len(methods) > 0 {
			evMethod := extractEventRequestMethod(ev)
			if evMethod != "" && !containsStringFold(methods, evMethod) {
				return false
			}
		}
		if q, ok := f["query"].(string); ok && q != "" {
			if !strings.Contains(strings.ToLower(string(raw)), strings.ToLower(q)) {
				return false
			}
		}
	}
	return true
}

func extractEventRequestMethod(ev map[string]any) string {
	eventObj, ok := ev["event"].(map[string]any)
	if !ok {
		return ""
	}
	reqObj, ok := eventObj["request"].(map[string]any)
	if !ok {
		return ""
	}
	m, _ := reqObj["method"].(string)
	return m
}

func toStringSlice(v any) ([]string, bool) {
	raw, ok := v.([]any)
	if !ok {
		return nil, false
	}
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		if s, ok := item.(string); ok {
			out = append(out, s)
		}
	}
	return out, true
}

func containsString(list []string, target string) bool {
	for _, s := range list {
		if s == target {
			return true
		}
	}
	return false
}

func containsStringFold(list []string, target string) bool {
	for _, s := range list {
		if strings.EqualFold(s, target) {
			return true
		}
	}
	return false
}

// Ensure model import stays referenced if extended later.
var _ = model.TailSession{}
