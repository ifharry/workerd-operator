/**
 * Zero-dependency real gRPC-Web client for workerd.v1.* Management API.
 *
 * Wire format (https://github.com/grpc/grpc/blob/master/doc/PROTOCOL-WEB.md):
 *   Request:  POST /grpc/workerd.v1.<Service>/<Method>
 *             Content-Type: application/grpc-web+json
 *             X-Grpc-Web: 1
 *             Body: [0x00, uint32-BE length, ...UTF-8 JSON payload]
 *   Response: One or more 5-byte framed messages:
 *             - Data frame    (flags = 0x00): UTF-8 JSON response object
 *             - Trailer frame (flags = 0x80): ASCII HTTP/1.1 headers (`grpc-status: 0\r\n...`)
 */

export const GRPC_STATUS_OK = 0;
export const GRPC_STATUS_INVALID_ARGUMENT = 3;
export const GRPC_STATUS_NOT_FOUND = 5;
export const GRPC_STATUS_ALREADY_EXISTS = 6;
export const GRPC_STATUS_PERMISSION_DENIED = 7;
export const GRPC_STATUS_FAILED_PRECONDITION = 9;
export const GRPC_STATUS_UNIMPLEMENTED = 12;
export const GRPC_STATUS_INTERNAL = 13;
export const GRPC_STATUS_UNAVAILABLE = 14;
export const GRPC_STATUS_UNAUTHENTICATED = 16;

export class GrpcWebError extends Error {
  readonly code: number;
  readonly httpStatus: number;

  constructor(code: number, message: string, httpStatus = 200) {
    super(message || `gRPC error ${code}`);
    this.name = 'GrpcWebError';
    this.code = code;
    this.httpStatus = httpStatus;
  }

  get isUnavailableOrUnimplemented(): boolean {
    return (
      this.code === GRPC_STATUS_UNIMPLEMENTED ||
      this.httpStatus === 404 ||
      this.httpStatus === 405 ||
      this.httpStatus === 501
    );
  }
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();

/** Encode a JSON payload into a real 5-byte gRPC-Web data frame (flags=0x00 + uint32 BE length). */
export function encodeGrpcWebFrame(payload: unknown): Uint8Array {
  const jsonBytes = encoder.encode(JSON.stringify(payload ?? {}));
  const frame = new Uint8Array(5 + jsonBytes.byteLength);
  frame[0] = 0x00;
  const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
  view.setUint32(1, jsonBytes.byteLength, false);
  frame.set(jsonBytes, 5);
  return frame;
}

export interface DecodedGrpcWebResponse<T> {
  data: T;
  trailers: Record<string, string>;
}

function base64ToBytes(b64: string): Uint8Array {
  const clean = b64.replace(/\s+/g, '');
  const binary = atob(clean);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

function parseTrailers(text: string): Record<string, string> {
  const trailers: Record<string, string> = {};
  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const colon = line.indexOf(':');
    if (colon <= 0) continue;
    const key = line.slice(0, colon).trim().toLowerCase();
    const val = line.slice(colon + 1).trim();
    trailers[key] = val;
  }
  return trailers;
}

/** Decode a binary gRPC-Web response stream containing 0x00 data frame(s) and 0x80 trailer frame. */
export function decodeGrpcWebFrames<T>(bytes: Uint8Array): DecodedGrpcWebResponse<T> {
  let offset = 0;
  let data: unknown = {};
  const trailers: Record<string, string> = {};

  while (offset + 5 <= bytes.byteLength) {
    const flags = bytes[offset];
    const view = new DataView(bytes.buffer, bytes.byteOffset + offset, 5);
    const length = view.getUint32(1, false);
    offset += 5;

    if (offset + length > bytes.byteLength) {
      throw new GrpcWebError(
        GRPC_STATUS_INTERNAL,
        `Malformed gRPC-Web frame: declared ${length} bytes, only ${bytes.byteLength - offset} available`
      );
    }

    const slice = bytes.subarray(offset, offset + length);
    offset += length;

    if ((flags & 0x80) === 0x80) {
      Object.assign(trailers, parseTrailers(decoder.decode(slice)));
    } else if (flags === 0x00 && length > 0) {
      const jsonText = decoder.decode(slice);
      try {
        data = JSON.parse(jsonText);
      } catch {
        throw new GrpcWebError(GRPC_STATUS_INTERNAL, `Invalid JSON in gRPC-Web data frame`);
      }
    }
  }

  return { data: data as T, trailers };
}

let grpcTokenProvider: () => string = () => {
  try {
    return localStorage.getItem('workerd_operator_api_token') || '';
  } catch {
    return '';
  }
};

export function setGrpcTokenProvider(fn: () => string): void {
  grpcTokenProvider = fn;
}

export interface GrpcCallStats {
  grpcCalls: number;
  fallbackCalls: number;
  lastMode: 'grpc-web' | 'rest-fallback' | 'idle';
}

const stats: GrpcCallStats = {
  grpcCalls: 0,
  fallbackCalls: 0,
  lastMode: 'idle',
};

export function getGrpcStats(): GrpcCallStats {
  return { ...stats };
}

export function recordRestFallback(): void {
  stats.fallbackCalls += 1;
  stats.lastMode = 'rest-fallback';
}

/**
 * Invoke a unary RPC on `/grpc/workerd.v1.<service>/<method>` using real 5-byte
 * framed `application/grpc-web+json`.
 */
export async function grpcUnary<Req extends object, Res>(
  service: string,
  method: string,
  request: Req,
  opts?: { signal?: AbortSignal; headers?: Record<string, string> }
): Promise<Res> {
  const url = `/grpc/workerd.v1.${service}/${method}`;
  const frame = encodeGrpcWebFrame(request);
  const bodyBuffer = frame.buffer.slice(
    frame.byteOffset,
    frame.byteOffset + frame.byteLength
  ) as ArrayBuffer;

  const headers = new Headers(opts?.headers);
  headers.set('Content-Type', 'application/grpc-web+json');
  headers.set('Accept', 'application/grpc-web+json, application/json');
  headers.set('X-Grpc-Web', '1');

  const token = grpcTokenProvider();
  if (token && !headers.has('Authorization')) {
    headers.set('Authorization', `Bearer ${token}`);
  }

  const res = await fetch(url, {
    method: 'POST',
    credentials: 'include',
    headers,
    body: bodyBuffer,
    signal: opts?.signal,
  });

  const contentType = (res.headers.get('content-type') || '').toLowerCase();

  // Handle non-200 HTTP errors (e.g. 404 when running against a server without /grpc mounted)
  if (!res.ok) {
    const errText = await res.text().catch(() => '');
    const headerStatus = res.headers.get('grpc-status');
    const headerMsg = res.headers.get('grpc-message');
    const grpcCode = headerStatus ? Number(headerStatus) : httpStatusToGrpcCode(res.status);
    let message = headerMsg ? safeDecodeURIComponent(headerMsg) : '';
    if (!message && errText) {
      try {
        const parsed = JSON.parse(errText) as Record<string, unknown>;
        message =
          (typeof parsed.message === 'string' && parsed.message) ||
          (typeof parsed.error === 'string' && parsed.error) ||
          errText.slice(0, 180);
      } catch {
        message = errText.slice(0, 180);
      }
    }
    throw new GrpcWebError(grpcCode, message || `HTTP ${res.status} ${res.statusText}`, res.status);
  }

  // Case 1: Framed binary or base64 gRPC-Web response
  if (contentType.includes('application/grpc-web')) {
    let rawBytes: Uint8Array;
    if (contentType.includes('grpc-web-text')) {
      const b64 = await res.text();
      rawBytes = base64ToBytes(b64);
    } else {
      rawBytes = new Uint8Array(await res.arrayBuffer());
    }

    const { data, trailers } = decodeGrpcWebFrames<Res>(rawBytes);
    const statusStr = trailers['grpc-status'] ?? res.headers.get('grpc-status');
    if (statusStr === undefined || statusStr === null || statusStr === '') {
      throw new GrpcWebError(
        GRPC_STATUS_INTERNAL,
        'Truncated gRPC-Web response: missing grpc-status trailer',
        res.status
      );
    }
    const grpcCode = Number(statusStr);
    if (grpcCode !== GRPC_STATUS_OK) {
      const rawMsg = trailers['grpc-message'] ?? res.headers.get('grpc-message') ?? '';
      throw new GrpcWebError(grpcCode, safeDecodeURIComponent(rawMsg) || `gRPC status ${grpcCode}`, res.status);
    }
    stats.grpcCalls += 1;
    stats.lastMode = 'grpc-web';
    return data;
  }

  // Case 2: Connect-Web / JSON unary response
  if (contentType.includes('application/json')) {
    const headerStatus = res.headers.get('grpc-status');
    const json = (await res.json()) as Res & { error?: string; message?: string };
    if (headerStatus && Number(headerStatus) !== GRPC_STATUS_OK) {
      const rawMsg = res.headers.get('grpc-message') || json.message || json.error || '';
      throw new GrpcWebError(Number(headerStatus), safeDecodeURIComponent(rawMsg), res.status);
    }
    stats.grpcCalls += 1;
    stats.lastMode = 'grpc-web';
    return json;
  }

  // Unexpected content-type (e.g., SPA index.html served for unknown /grpc route)
  throw new GrpcWebError(
    GRPC_STATUS_UNIMPLEMENTED,
    `Unexpected response content-type "${contentType || 'none'}" from ${url}`,
    404
  );
}

function httpStatusToGrpcCode(status: number): number {
  switch (status) {
    case 400:
      return GRPC_STATUS_INVALID_ARGUMENT;
    case 401:
      return GRPC_STATUS_UNAUTHENTICATED;
    case 403:
      return GRPC_STATUS_PERMISSION_DENIED;
    case 404:
      return GRPC_STATUS_NOT_FOUND;
    case 409:
      return GRPC_STATUS_ALREADY_EXISTS;
    case 412:
      return GRPC_STATUS_FAILED_PRECONDITION;
    case 501:
      return GRPC_STATUS_UNIMPLEMENTED;
    case 503:
      return GRPC_STATUS_UNAVAILABLE;
    default:
      return GRPC_STATUS_INTERNAL;
  }
}

function safeDecodeURIComponent(v: string): string {
  try {
    return decodeURIComponent(v);
  } catch {
    return v;
  }
}

/**
 * Helper to call gRPC-Web first and transparently fall back to REST only when
 * `/grpc/*` is not yet mounted on the connected server.
 */
export async function grpcWithFallback<Out, Req extends object = Record<string, unknown>, GrpcRes = Record<string, unknown>>(
  service: string,
  method: string,
  request: Req,
  mapGrpc: (res: GrpcRes) => NoInfer<Out>,
  restFallback: () => Promise<Out>
): Promise<Out> {
  let grpcRes: GrpcRes;
  try {
    grpcRes = await grpcUnary<Req, GrpcRes>(service, method, request);
  } catch (err) {
    if (err instanceof GrpcWebError && err.isUnavailableOrUnimplemented) {
      recordRestFallback();
      return restFallback();
    }
    if (err instanceof TypeError) {
      recordRestFallback();
      return restFallback();
    }
    throw err;
  }
  return mapGrpc(grpcRes);
}
