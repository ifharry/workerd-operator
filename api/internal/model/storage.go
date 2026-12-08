package model

// R2BackingConfig represents the configured backing storage provider for an R2 bucket
// (S3/MinIO/GCS/R2, filesystem PVC path, or dev memory). Secret keys are never returned in reads.
type R2BackingConfig struct {
	Provider        string `json:"provider"` // "s3" | "filesystem" | "memory" | "unconfigured"
	Endpoint        string `json:"endpoint,omitempty"`
	Region          string `json:"region,omitempty"`
	BackingBucket   string `json:"backing_bucket,omitempty"`
	Prefix          string `json:"prefix,omitempty"`
	Path            string `json:"path,omitempty"`
	AccessKeyID     string `json:"access_key_id,omitempty"`
	SecretAccessKey string `json:"secret_access_key,omitempty"`
	HasCredentials  bool   `json:"has_credentials,omitempty"`
}

// Sanitized returns a copy of R2BackingConfig with SecretAccessKey stripped for read APIs.
func (c R2BackingConfig) Sanitized() R2BackingConfig {
	cp := c
	if cp.SecretAccessKey != "" {
		cp.HasCredentials = true
	}
	cp.SecretAccessKey = ""
	return cp
}
