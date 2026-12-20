package config

import (
	sandboxconfig "github.com/xiaods/k8e/pkg/sandboxmatrix/config"
)

// ValidateAdvertiseHostname validates a value supplied for the sandbox
// gateway's external advertise hostname. It lives in
// pkg/sandboxmatrix/config (KIP-34 D2: the embedded control plane is
// deleted; the gateway owns this validation). Delegated here for the
// remaining control-plane consumers during the transition.
func ValidateAdvertiseHostname(name string) error {
	return sandboxconfig.ValidateAdvertiseHostname(name)
}
