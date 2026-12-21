package util

import (
	pkgutil "github.com/xiaods/k8e/pkg/util"
)

// HasSuffixI returns true if string s has any of the given suffixes, ignoring
// case. It lives in pkg/util (KIP-34 D2: the agent packages are deleted;
// kept-surface consumers resolve it there). Delegated here for the remaining
// agent consumers during the transition.
func HasSuffixI(s string, suffixes ...string) bool {
	return pkgutil.HasSuffixI(s, suffixes...)
}
