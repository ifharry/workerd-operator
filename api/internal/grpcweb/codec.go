package grpcweb

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protoreflect"
)

// Standard gRPC status codes (docs/GRPC_WEB.md §3).
const (
	CodeOK                 = 0
	CodeInvalidArgument    = 3
	CodeNotFound           = 5
	CodeAlreadyExists      = 6
	CodePermissionDenied   = 7
	CodeFailedPrecondition = 9
	CodeUnimplemented      = 12
	CodeInternal           = 13
	CodeUnavailable        = 14
	CodeUnauthenticated    = 16
)

// gRPC-Web frame flag bytes (PROTOCOL-WEB.md).
const (
	FrameFlagData    byte = 0x00
	FrameFlagTrailer byte = 0x80
	maxFrameBytes         = 32 * 1024 * 1024 // 32 MiB
)

// StatusError carries a gRPC status code and human-readable message.
type StatusError struct {
	Code    int
	Message string
}

func (e *StatusError) Error() string {
	return fmt.Sprintf("grpc status %d: %s", e.Code, e.Message)
}

// NewStatusError creates a gRPC StatusError.
func NewStatusError(code int, msg string) *StatusError {
	return &StatusError{Code: code, Message: msg}
}

// HTTPStatusForCode maps a gRPC status code to its HTTP status for Connect-Web JSON responses.
func HTTPStatusForCode(code int) int {
	switch code {
	case CodeOK:
		return http.StatusOK
	case CodeInvalidArgument:
		return http.StatusBadRequest
	case CodeNotFound:
		return http.StatusNotFound
	case CodeAlreadyExists:
		return http.StatusConflict
	case CodePermissionDenied:
		return http.StatusForbidden
	case CodeFailedPrecondition:
		return http.StatusPreconditionFailed
	case CodeUnimplemented:
		return http.StatusNotImplemented
	case CodeUnavailable:
		return http.StatusServiceUnavailable
	case CodeUnauthenticated:
		return http.StatusUnauthorized
	default:
		return http.StatusInternalServerError
	}
}

// WireFormat identifies the negotiated gRPC-Web or Connect-Web wire encoding.
type WireFormat int

const (
	FormatGRPCWebProto WireFormat = iota
	FormatGRPCWebTextProto
	FormatGRPCWebJSON
	FormatGRPCWebTextJSON
	FormatConnectJSON
)

// NegotiateWireFormat inspects the request Content-Type (and Accept fallback) to pick the wire format.
func NegotiateWireFormat(contentType string) WireFormat {
	ct := strings.ToLower(strings.TrimSpace(contentType))
	if idx := strings.IndexByte(ct, ';'); idx >= 0 {
		ct = strings.TrimSpace(ct[:idx])
	}
	switch ct {
	case "application/grpc-web+json":
		return FormatGRPCWebJSON
	case "application/grpc-web-text+json":
		return FormatGRPCWebTextJSON
	case "application/grpc-web-text", "application/grpc-web-text+proto":
		return FormatGRPCWebTextProto
	case "application/grpc-web", "application/grpc-web+proto":
		return FormatGRPCWebProto
	case "application/json", "":
		return FormatConnectJSON
	default:
		if strings.HasPrefix(ct, "application/grpc-web-text") {
			if strings.Contains(ct, "json") {
				return FormatGRPCWebTextJSON
			}
			return FormatGRPCWebTextProto
		}
		if strings.HasPrefix(ct, "application/grpc-web") {
			if strings.Contains(ct, "json") {
				return FormatGRPCWebJSON
			}
			return FormatGRPCWebProto
		}
		return FormatConnectJSON
	}
}

// ResponseContentType returns the response Content-Type header for this wire format.
func (f WireFormat) ResponseContentType() string {
	switch f {
	case FormatGRPCWebProto:
		return "application/grpc-web+proto"
	case FormatGRPCWebTextProto:
		return "application/grpc-web-text+proto"
	case FormatGRPCWebJSON:
		return "application/grpc-web+json"
	case FormatGRPCWebTextJSON:
		return "application/grpc-web-text+json"
	default:
		return "application/json"
	}
}

// IsFramed returns true for all gRPC-Web 5-byte framed formats.
func (f WireFormat) IsFramed() bool {
	return f != FormatConnectJSON
}

// IsText returns true for base64-encoded gRPC-Web text formats.
func (f WireFormat) IsText() bool {
	return f == FormatGRPCWebTextProto || f == FormatGRPCWebTextJSON
}

// IsJSON returns true for JSON payload formats (framed or Connect-Web).
func (f WireFormat) IsJSON() bool {
	return f == FormatGRPCWebJSON || f == FormatGRPCWebTextJSON || f == FormatConnectJSON
}

// EncodeFrame creates a single 5-byte length-prefixed gRPC-Web frame.
func EncodeFrame(flag byte, payload []byte) []byte {
	frame := make([]byte, 5+len(payload))
	frame[0] = flag
	binary.BigEndian.PutUint32(frame[1:5], uint32(len(payload)))
	copy(frame[5:], payload)
	return frame
}

// EncodeDataFrame encodes a gRPC-Web data frame (flags = 0x00).
func EncodeDataFrame(payload []byte) []byte {
	return EncodeFrame(FrameFlagData, payload)
}

// EncodeTrailerFrame encodes a gRPC-Web trailer frame (flags = 0x80) with grpc-status & grpc-message.
func EncodeTrailerFrame(code int, msg string) []byte {
	var b strings.Builder
	b.WriteString("grpc-status: ")
	b.WriteString(strconv.Itoa(code))
	b.WriteString("\r\n")
	if msg != "" {
		b.WriteString("grpc-message: ")
		b.WriteString(percentEncodeTrailer(msg))
		b.WriteString("\r\n")
	}
	return EncodeFrame(FrameFlagTrailer, []byte(b.String()))
}

// Frame represents a decoded 5-byte gRPC-Web frame.
type Frame struct {
	Flags   byte
	Payload []byte
}

// DecodeFrames parses one or more sequential 5-byte gRPC-Web frames from raw binary bytes.
func DecodeFrames(raw []byte) ([]Frame, error) {
	var frames []Frame
	offset := 0
	for offset < len(raw) {
		if len(raw)-offset < 5 {
			return nil, fmt.Errorf("truncated gRPC-Web frame header (%d bytes remaining)", len(raw)-offset)
		}
		flags := raw[offset]
		length := int(binary.BigEndian.Uint32(raw[offset+1 : offset+5]))
		offset += 5
		if length > maxFrameBytes || offset+length > len(raw) {
			return nil, fmt.Errorf("invalid gRPC-Web frame length %d (available %d)", length, len(raw)-offset)
		}
		payload := make([]byte, length)
		copy(payload, raw[offset:offset+length])
		offset += length
		frames = append(frames, Frame{Flags: flags, Payload: payload})
	}
	return frames, nil
}

// ParseTrailers parses ASCII HTTP/1.1-style trailer lines from a 0x80 trailer frame payload.
func ParseTrailers(payload []byte) map[string]string {
	out := make(map[string]string)
	for _, line := range strings.Split(string(payload), "\r\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if idx := strings.IndexByte(line, ':'); idx > 0 {
			k := strings.ToLower(strings.TrimSpace(line[:idx]))
			v := strings.TrimSpace(line[idx+1:])
			if k == "grpc-message" {
				if decoded, err := url.PathUnescape(v); err == nil {
					v = decoded
				}
			}
			out[k] = v
		}
	}
	return out
}

// DecodeRequest reads and decodes a gRPC-Web or Connect-Web HTTP request body into msg.
func DecodeRequest(body io.Reader, format WireFormat, msg proto.Message) error {
	raw, err := io.ReadAll(io.LimitReader(body, maxFrameBytes+1))
	if err != nil {
		return NewStatusError(CodeInvalidArgument, "failed to read request body: "+err.Error())
	}
	if len(raw) > maxFrameBytes {
		return NewStatusError(CodeInvalidArgument, "request payload exceeds 32 MiB limit")
	}

	var payload []byte
	if format.IsFramed() {
		if len(bytes.TrimSpace(raw)) == 0 {
			payload = nil
		} else {
			bin := raw
			if format.IsText() {
				trimmed := strings.TrimSpace(string(raw))
				decoded, decErr := base64.StdEncoding.DecodeString(trimmed)
				if decErr != nil {
					decoded, decErr = base64.RawStdEncoding.DecodeString(trimmed)
					if decErr != nil {
						return NewStatusError(CodeInvalidArgument, "invalid base64 gRPC-Web-text payload: "+decErr.Error())
					}
				}
				bin = decoded
			}
			frames, frameErr := DecodeFrames(bin)
			if frameErr != nil {
				return NewStatusError(CodeInvalidArgument, frameErr.Error())
			}
			for _, f := range frames {
				if f.Flags == FrameFlagData {
					payload = f.Payload
					break
				}
			}
		}
	} else {
		payload = bytes.TrimSpace(raw)
	}

	if len(payload) == 0 {
		return nil
	}

	if format.IsJSON() {
		if err := UnmarshalProtoJSON(payload, msg); err != nil {
			return NewStatusError(CodeInvalidArgument, "invalid JSON request: "+err.Error())
		}
		return nil
	}
	if err := proto.Unmarshal(payload, msg); err != nil {
		return NewStatusError(CodeInvalidArgument, "invalid protobuf request: "+err.Error())
	}
	return nil
}

// jsonOverride allows a response wrapper to customize JSON serialization (e.g. enriching
// BindingCatalogEntry with Phase 6 downstream fields while keeping proto binary intact).
type jsonOverride interface {
	MarshalGRPCWebJSON() ([]byte, error)
}

// WriteResponse serializes msg (or an error) according to the negotiated WireFormat.
func WriteResponse(w http.ResponseWriter, format WireFormat, msg proto.Message, rpcErr error) {
	code := CodeOK
	errMsg := ""
	if rpcErr != nil {
		var se *StatusError
		if errors.As(rpcErr, &se) {
			code = se.Code
			errMsg = se.Message
		} else {
			code = CodeInternal
			errMsg = rpcErr.Error()
		}
	}

	w.Header().Set("Content-Type", format.ResponseContentType())
	w.Header().Set("X-Grpc-Web", "1")

	// Connect-Web raw JSON mode: HTTP status mirrors gRPC status code; headers carry Grpc-Status.
	if !format.IsFramed() {
		w.Header().Set("Grpc-Status", strconv.Itoa(code))
		if errMsg != "" {
			w.Header().Set("Grpc-Message", percentEncodeTrailer(errMsg))
		}
		if code != CodeOK {
			w.WriteHeader(HTTPStatusForCode(code))
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code":    code,
				"message": errMsg,
			})
			return
		}
		data, err := marshalJSONMessage(msg)
		if err != nil {
			w.Header().Set("Grpc-Status", strconv.Itoa(CodeInternal))
			w.Header().Set("Grpc-Message", percentEncodeTrailer(err.Error()))
			w.WriteHeader(http.StatusInternalServerError)
			_ = json.NewEncoder(w).Encode(map[string]any{"code": CodeInternal, "message": err.Error()})
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(data)
		return
	}

	// gRPC-Web framed response: HTTP status is ALWAYS 200 OK per gRPC-Web spec;
	// trailers are delivered inside the 0x80 trailer frame (and mirrored in headers on error).
	var buf bytes.Buffer
	if code == CodeOK && msg != nil {
		var payload []byte
		var err error
		if format.IsJSON() {
			payload, err = marshalJSONMessage(msg)
		} else {
			payload, err = proto.Marshal(msg)
		}
		if err != nil {
			code = CodeInternal
			errMsg = "marshal response: " + err.Error()
		} else {
			buf.Write(EncodeDataFrame(payload))
		}
	}

	if code != CodeOK {
		w.Header().Set("Grpc-Status", strconv.Itoa(code))
		w.Header().Set("Grpc-Message", percentEncodeTrailer(errMsg))
	}
	buf.Write(EncodeTrailerFrame(code, errMsg))

	w.WriteHeader(http.StatusOK)
	if format.IsText() {
		_, _ = w.Write([]byte(base64.StdEncoding.EncodeToString(buf.Bytes())))
		return
	}
	_, _ = w.Write(buf.Bytes())
}

func marshalJSONMessage(msg proto.Message) ([]byte, error) {
	if msg == nil {
		return []byte("{}"), nil
	}
	if ov, ok := msg.(jsonOverride); ok {
		return ov.MarshalGRPCWebJSON()
	}
	return MarshalProtoJSON(msg)
}

// UnmarshalProtoJSON decodes Proto3 JSON into msg, accepting both camelCase and snake_case field names.
func UnmarshalProtoJSON(data []byte, msg proto.Message) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	opts := protojson.UnmarshalOptions{
		DiscardUnknown: true,
	}
	return opts.Unmarshal(trimmed, msg)
}

// MarshalProtoJSON marshals a proto.Message into deterministic camelCase Proto3 JSON
// with unpopulated repeated/map fields emitted as []/{} and int64/uint64 emitted as JSON numbers
// for ergonomic TypeScript/JavaScript consumption.
func MarshalProtoJSON(msg proto.Message) ([]byte, error) {
	if msg == nil {
		return []byte("{}"), nil
	}
	return json.Marshal(protoMessageToMap(msg.ProtoReflect()))
}

func protoMessageToMap(m protoreflect.Message) map[string]any {
	if !m.IsValid() {
		return map[string]any{}
	}
	fields := m.Descriptor().Fields()
	out := make(map[string]any, fields.Len())
	for i := 0; i < fields.Len(); i++ {
		fd := fields.Get(i)
		name := fd.JSONName()
		if fd.IsList() {
			list := m.Get(fd).List()
			arr := make([]any, list.Len())
			for j := 0; j < list.Len(); j++ {
				arr[j] = protoValueToAny(fd, list.Get(j))
			}
			out[name] = arr
			continue
		}
		if fd.IsMap() {
			mp := m.Get(fd).Map()
			obj := make(map[string]any, mp.Len())
			mp.Range(func(k protoreflect.MapKey, v protoreflect.Value) bool {
				obj[k.String()] = protoValueToAny(fd.MapValue(), v)
				return true
			})
			out[name] = obj
			continue
		}
		if fd.Kind() == protoreflect.MessageKind {
			if !m.Has(fd) {
				out[name] = nil
				continue
			}
			out[name] = protoMessageToMap(m.Get(fd).Message())
			continue
		}
		out[name] = protoValueToAny(fd, m.Get(fd))
	}
	return out
}

func protoValueToAny(fd protoreflect.FieldDescriptor, v protoreflect.Value) any {
	switch fd.Kind() {
	case protoreflect.BoolKind:
		return v.Bool()
	case protoreflect.Int32Kind, protoreflect.Sint32Kind, protoreflect.Sfixed32Kind:
		return int32(v.Int())
	case protoreflect.Int64Kind, protoreflect.Sint64Kind, protoreflect.Sfixed64Kind:
		return v.Int()
	case protoreflect.Uint32Kind, protoreflect.Fixed32Kind:
		return uint32(v.Uint())
	case protoreflect.Uint64Kind, protoreflect.Fixed64Kind:
		return v.Uint()
	case protoreflect.FloatKind:
		return float32(v.Float())
	case protoreflect.DoubleKind:
		return v.Float()
	case protoreflect.StringKind:
		return v.String()
	case protoreflect.BytesKind:
		return base64.StdEncoding.EncodeToString(v.Bytes())
	case protoreflect.EnumKind:
		if ev := fd.Enum().Values().ByNumber(v.Enum()); ev != nil {
			return string(ev.Name())
		}
		return int32(v.Enum())
	case protoreflect.MessageKind:
		return protoMessageToMap(v.Message())
	default:
		return v.Interface()
	}
}

func percentEncodeTrailer(s string) string {
	// Per gRPC spec, grpc-message is percent-encoded UTF-8 (preserving readable ASCII except %, \r, \n).
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c >= 0x20 && c <= 0x7e && c != '%' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}
