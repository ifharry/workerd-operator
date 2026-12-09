package gateway

import (
	"context"
	"net"
	"sort"
	"strings"

	"github.com/ifharry/workerd-operator/api/internal/model"
)

// RouteMatchResult describes how an incoming HTTP request matched a Worker.
type RouteMatchResult struct {
	WorkerName  string
	ForwardPath string
	MatchHeader string // Value for X-Workerd-Route-Match header
	Kind        string // "custom-domain" | "route" | "subdomain" | "path"
}

// StripHostPort normalizes an HTTP Host header to lowercase without port.
func StripHostPort(hostHeader string) string {
	host := strings.ToLower(strings.TrimSpace(hostHeader))
	if host == "" {
		return ""
	}
	if h, _, err := net.SplitHostPort(host); err == nil {
		return h
	}
	// Handle IPv6 brackets without port or bare host.
	return strings.Trim(host, "[]")
}

// MatchCustomDomainOrRoute resolves an incoming (host, path) against registered Custom Domains
// and wildcard Custom Routes using strict deterministic precedence (docs/PROTOCOL.md §11.2):
//  1. Exact Custom Domain match (hostname == host)
//  2. Priority-sorted wildcard Custom Route match (ascending priority, descending specificity)
func MatchCustomDomainOrRoute(
	domains []model.CustomDomain,
	routes []model.CustomRoute,
	hostHeader, reqPath string,
) (RouteMatchResult, bool) {
	host := StripHostPort(hostHeader)
	if host == "" {
		return RouteMatchResult{}, false
	}
	if reqPath == "" {
		reqPath = "/"
	}

	// 1. Exact Custom Domain match
	for _, dom := range domains {
		if dom.Hostname != "" && strings.EqualFold(dom.Hostname, host) {
			return RouteMatchResult{
				WorkerName:  dom.WorkerName,
				ForwardPath: reqPath,
				MatchHeader: "custom-domain:" + dom.Hostname,
				Kind:        "custom-domain",
			}, true
		}
	}

	// 2. Wildcard Custom Route match (ascending priority, descending specificity)
	type candidate struct {
		rt          model.CustomRoute
		priority    int
		specificity int
	}
	var matches []candidate
	for _, rt := range routes {
		if rt.Pattern == "" || rt.WorkerName == "" {
			continue
		}
		if ok, spec := MatchRoutePattern(rt.Pattern, host, reqPath); ok {
			prio := rt.Priority
			if prio == 0 {
				prio = 100
			}
			matches = append(matches, candidate{
				rt:          rt,
				priority:    prio,
				specificity: spec,
			})
		}
	}
	if len(matches) == 0 {
		return RouteMatchResult{}, false
	}
	sort.Slice(matches, func(i, j int) bool {
		if matches[i].priority != matches[j].priority {
			return matches[i].priority < matches[j].priority
		}
		if matches[i].specificity != matches[j].specificity {
			return matches[i].specificity > matches[j].specificity
		}
		return matches[i].rt.Pattern < matches[j].rt.Pattern
	})
	best := matches[0].rt
	return RouteMatchResult{
		WorkerName:  best.WorkerName,
		ForwardPath: reqPath,
		MatchHeader: "route:" + best.Pattern,
		Kind:        "route",
	}, true
}

// MatchRoutePattern evaluates a Cloudflare Workers route pattern (e.g. "api.example.com/v1/*",
// "*.example.com/api/*", "*example.com/*", "*/health") against a normalized host and request path.
// Returns (matched, specificityScore) where higher specificity means a more exact match.
func MatchRoutePattern(pattern, host, reqPath string) (bool, int) {
	pat := strings.TrimSpace(pattern)
	pat = strings.TrimPrefix(pat, "https://")
	pat = strings.TrimPrefix(pat, "http://")
	if pat == "" {
		return false, 0
	}

	var patHost, patPath string
	if idx := strings.IndexByte(pat, '/'); idx >= 0 {
		patHost = strings.ToLower(pat[:idx])
		patPath = pat[idx:]
	} else {
		patHost = strings.ToLower(pat)
		patPath = "/*"
	}
	if reqPath == "" {
		reqPath = "/"
	}

	hostMatched, hostSpec := matchHostPattern(patHost, strings.ToLower(host))
	if !hostMatched {
		return false, 0
	}
	pathMatched, pathSpec := matchPathPattern(patPath, reqPath)
	if !pathMatched {
		return false, 0
	}
	return true, hostSpec*100000 + pathSpec
}

func matchHostPattern(patHost, host string) (bool, int) {
	if patHost == "" || host == "" {
		return false, 0
	}
	if patHost == "*" {
		return true, 1
	}
	if !strings.Contains(patHost, "*") {
		if patHost == host {
			return true, 10000 + len(patHost)
		}
		return false, 0
	}
	// Leading "*.example.com" matches subdomains ("a.example.com", "a.b.example.com"), not bare "example.com".
	if strings.HasPrefix(patHost, "*.") && strings.Count(patHost, "*") == 1 {
		suffix := patHost[1:] // ".example.com"
		if strings.HasSuffix(host, suffix) && len(host) > len(suffix) {
			return true, 1000 + len(suffix)
		}
		return false, 0
	}
	if wildcardMatch(patHost, host) {
		literals := len(patHost) - strings.Count(patHost, "*")
		return true, 500 + literals
	}
	return false, 0
}

func matchPathPattern(patPath, reqPath string) (bool, int) {
	if patPath == "" || patPath == "/*" || patPath == "*" {
		return true, 1
	}
	if !strings.Contains(patPath, "*") {
		if patPath == reqPath {
			return true, 10000 + len(patPath)
		}
		return false, 0
	}
	// Special Cloudflare convenience: "/api/*" matches "/api/", "/api/foo", AND "/api" (optional trailing slash).
	if strings.HasSuffix(patPath, "/*") && strings.Count(patPath, "*") == 1 {
		prefix := strings.TrimSuffix(patPath, "*") // e.g. "/api/"
		bare := strings.TrimSuffix(prefix, "/")    // e.g. "/api"
		if strings.HasPrefix(reqPath, prefix) || (bare != "" && reqPath == bare) {
			return true, 1000 + len(prefix)
		}
		return false, 0
	}
	if wildcardMatch(patPath, reqPath) {
		literals := len(patPath) - strings.Count(patPath, "*")
		return true, 500 + literals
	}
	return false, 0
}

// wildcardMatch performs linear-time '*' glob matching against s.
func wildcardMatch(pattern, s string) bool {
	pIdx, sIdx := 0, 0
	starIdx, matchIdx := -1, 0
	for sIdx < len(s) {
		if pIdx < len(pattern) && pattern[pIdx] == s[sIdx] {
			pIdx++
			sIdx++
		} else if pIdx < len(pattern) && pattern[pIdx] == '*' {
			starIdx = pIdx
			matchIdx = sIdx
			pIdx++
		} else if starIdx != -1 {
			pIdx = starIdx + 1
			matchIdx++
			sIdx = matchIdx
		} else {
			return false
		}
	}
	for pIdx < len(pattern) && pattern[pIdx] == '*' {
		pIdx++
	}
	return pIdx == len(pattern)
}

// MatchRequest resolves an incoming HTTP request using exact precedence:
//  1. Custom Domain (exact hostname)
//  2. Priority-sorted wildcard Custom Route (host + path)
//  3. Worker Subdomain (<worker>.<PUBLIC_DOMAIN>)
//
// (Path prefix /w/:worker/* is dispatched separately after control-plane routes.)
func (g *Gateway) MatchRequest(ctx context.Context, hostHeader, reqPath string) (RouteMatchResult, bool) {
	if g.store != nil {
		domains, _ := g.store.ListCustomDomains(ctx, "")
		routes, _ := g.store.ListCustomRoutes(ctx, "")
		if res, ok := MatchCustomDomainOrRoute(domains, routes, hostHeader, reqPath); ok {
			return res, true
		}
	}
	if workerName, ok := g.MatchHost(hostHeader); ok {
		p := reqPath
		if p == "" {
			p = "/"
		}
		return RouteMatchResult{
			WorkerName:  workerName,
			ForwardPath: p,
			MatchHeader: "subdomain:" + workerName,
			Kind:        "subdomain",
		}, true
	}
	return RouteMatchResult{}, false
}
