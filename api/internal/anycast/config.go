package anycast

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
)

// POPConfig defines a single regional POP backend managed by the Anycast Edge Router.
type POPConfig struct {
	POPID      string   `json:"pop_id"`
	Name       string   `json:"name,omitempty"`
	Region     string   `json:"region"`
	Coast      string   `json:"coast"`
	Role       string   `json:"role"` // "primary_ingress" | "edge"
	APIURL     string   `json:"api_url"`
	WorkerdURL string   `json:"workerd_url,omitempty"`
	CIDRs      []string `json:"cidrs,omitempty"`
}

// Config holds runtime configuration for the Anycast Edge Router.
type Config struct {
	ListenAddr          string
	VIPs                []string
	Domain              string
	HealthInterval      time.Duration
	HealthTimeout       time.Duration
	DataPlaneViaGateway bool
	POPs                []POPConfig
}

// LoadConfigFromEnv parses Anycast Router configuration from environment variables.
func LoadConfigFromEnv() (Config, error) {
	listenAddr := strings.TrimSpace(os.Getenv("LISTEN_ADDR"))
	if listenAddr == "" {
		if p := strings.TrimSpace(os.Getenv("ANYCAST_PORT")); p != "" {
			if strings.HasPrefix(p, ":") {
				listenAddr = p
			} else {
				listenAddr = ":" + p
			}
		} else {
			listenAddr = ":8787"
		}
	}

	vips := splitCSV(os.Getenv("ANYCAST_VIPS"))
	if len(vips) == 0 {
		vips = splitCSV(os.Getenv("ANYCAST_IPS"))
	}
	if len(vips) == 0 {
		vips = []string{"198.51.100.10", "203.0.113.10"}
	}

	domain := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(os.Getenv("ANYCAST_DOMAIN"))), ".")
	if domain == "" {
		domain = "edge.workerd.local"
	}

	healthInterval := 2 * time.Second
	if raw := strings.TrimSpace(os.Getenv("ANYCAST_HEALTH_INTERVAL_MS")); raw != "" {
		if ms, err := strconv.Atoi(raw); err == nil && ms > 0 {
			healthInterval = time.Duration(ms) * time.Millisecond
		}
	}

	healthTimeout := 1500 * time.Millisecond
	if raw := strings.TrimSpace(os.Getenv("ANYCAST_HEALTH_TIMEOUT_MS")); raw != "" {
		if ms, err := strconv.Atoi(raw); err == nil && ms > 0 {
			healthTimeout = time.Duration(ms) * time.Millisecond
		}
	}

	pops, err := ParsePOPsSpec(os.Getenv("ANYCAST_POPS"))
	if err != nil {
		return Config{}, err
	}

	viaGateway := false
	if raw := strings.ToLower(strings.TrimSpace(os.Getenv("ANYCAST_DATA_PLANE_VIA_GATEWAY"))); raw == "true" || raw == "1" || raw == "yes" {
		viaGateway = true
	}

	return Config{
		ListenAddr:          listenAddr,
		VIPs:                vips,
		Domain:              domain,
		HealthInterval:      healthInterval,
		HealthTimeout:       healthTimeout,
		DataPlaneViaGateway: viaGateway,
		POPs:                pops,
	}, nil
}

// ParsePOPsSpec parses ANYCAST_POPS from either a JSON array or a compact comma-separated
// pipe-delimited spec:
//
//	pop-us-east|us-east-1|east|primary_ingress|http://api-east:8787|http://workerd-east:8080,pop-us-west|us-west-2|west|edge|http://api-west:8787|http://workerd-west:8080
func ParsePOPsSpec(raw string) ([]POPConfig, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, nil
	}

	var pops []POPConfig
	if strings.HasPrefix(trimmed, "[") {
		if err := json.Unmarshal([]byte(trimmed), &pops); err != nil {
			return nil, fmt.Errorf("parse ANYCAST_POPS JSON: %w", err)
		}
	} else {
		entries := strings.Split(trimmed, ",")
		pops = make([]POPConfig, 0, len(entries))
		for _, entry := range entries {
			entry = strings.TrimSpace(entry)
			if entry == "" {
				continue
			}
			fields := strings.Split(entry, "|")
			if len(fields) < 5 {
				return nil, fmt.Errorf("invalid ANYCAST_POPS entry %q: expected at least 5 pipe-delimited fields (pop_id|region|coast|role|api_url[|workerd_url[|cidrs[|name]]])", entry)
			}
			p := POPConfig{
				POPID:  strings.TrimSpace(fields[0]),
				Region: strings.TrimSpace(fields[1]),
				Coast:  strings.ToLower(strings.TrimSpace(fields[2])),
				Role:   strings.ToLower(strings.TrimSpace(fields[3])),
				APIURL: strings.TrimRight(strings.TrimSpace(fields[4]), "/"),
			}
			if len(fields) >= 6 {
				p.WorkerdURL = strings.TrimRight(strings.TrimSpace(fields[5]), "/")
			}
			if len(fields) >= 7 && strings.TrimSpace(fields[6]) != "" {
				for _, c := range strings.Split(fields[6], ";") {
					if cs := strings.TrimSpace(c); cs != "" {
						p.CIDRs = append(p.CIDRs, cs)
					}
				}
			}
			if len(fields) >= 8 {
				p.Name = strings.TrimSpace(fields[7])
			}
			pops = append(pops, p)
		}
	}

	for i := range pops {
		if pops[i].POPID == "" {
			return nil, fmt.Errorf("ANYCAST_POPS[%d]: pop_id is required", i)
		}
		if pops[i].APIURL == "" && pops[i].WorkerdURL == "" {
			return nil, fmt.Errorf("ANYCAST_POPS[%d] (%s): api_url or workerd_url is required", i, pops[i].POPID)
		}
		pops[i].APIURL = strings.TrimRight(strings.TrimSpace(pops[i].APIURL), "/")
		pops[i].WorkerdURL = strings.TrimRight(strings.TrimSpace(pops[i].WorkerdURL), "/")
		pops[i].Coast = strings.ToLower(strings.TrimSpace(pops[i].Coast))
		if pops[i].Coast == "" {
			pops[i].Coast = config.InferCoast(pops[i].POPID, pops[i].Region)
		}
		pops[i].Role = strings.ToLower(strings.TrimSpace(pops[i].Role))
		if pops[i].Role == "" {
			pops[i].Role = "edge"
		}
		if pops[i].Name == "" {
			pops[i].Name = defaultPOPName(pops[i].POPID, pops[i].Region)
		}
	}
	return pops, nil
}

func defaultPOPName(popID, region string) string {
	lower := strings.ToLower(popID + " " + region)
	switch {
	case strings.Contains(lower, "us-east") || strings.Contains(lower, "iad"):
		return "US East (Virginia)"
	case strings.Contains(lower, "us-west") || strings.Contains(lower, "pdx") || strings.Contains(lower, "sjc"):
		return "US West (Oregon)"
	case strings.Contains(lower, "eu-west") || strings.Contains(lower, "lhr"):
		return "EU West (London)"
	case strings.Contains(lower, "eu-central") || strings.Contains(lower, "fra"):
		return "EU Central (Frankfurt)"
	case strings.Contains(lower, "ap-northeast") || strings.Contains(lower, "nrt"):
		return "AP Northeast (Tokyo)"
	default:
		return popID
	}
}

func splitCSV(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if s := strings.TrimSpace(p); s != "" {
			out = append(out, s)
		}
	}
	return out
}
