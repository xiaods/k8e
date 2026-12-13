package v1alpha1

import "encoding/json"

// Build log tail (KIP-31 §6.1, D8). Build logs ride a CRD annotation so the
// status endpoint answers from any node; the retained tail is diagnostics —
// the full transcript cursor is a follow-up. Both the e2b build store and
// the build controller share these helpers.
const (
	// TemplateLogsAnnotation carries the build log tail (JSON array).
	TemplateLogsAnnotation = "sandbox.k8e.io/build-logs"
	// TemplateLogTailLines caps the retained log tail.
	TemplateLogTailLines = 200
	// TemplateLogMaxLineBytes caps one retained log line.
	TemplateLogMaxLineBytes = 512
)

// AppendTemplateLogLines appends with the tail cap and per-line truncation.
func AppendTemplateLogLines(existing, lines []string) []string {
	for _, l := range lines {
		if len(l) > TemplateLogMaxLineBytes {
			l = l[:TemplateLogMaxLineBytes]
		}
		existing = append(existing, l)
	}
	if len(existing) > TemplateLogTailLines {
		existing = existing[len(existing)-TemplateLogTailLines:]
	}
	return existing
}

// EncodeTemplateLogs renders the log tail for the annotation.
func EncodeTemplateLogs(lines []string) string {
	if lines == nil {
		lines = []string{}
	}
	b, _ := json.Marshal(lines)
	return string(b)
}

// DecodeTemplateLogs parses the log tail annotation.
func DecodeTemplateLogs(s string) []string {
	if s == "" {
		return nil
	}
	var out []string
	if err := json.Unmarshal([]byte(s), &out); err != nil {
		return nil
	}
	return out
}
