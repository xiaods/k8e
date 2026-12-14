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
	// TemplateLogsMaxAnnotationBytes caps the encoded tail: CRD annotations
	// hold 256 KiB total, and JSON escaping can inflate a line well past its
	// raw length, so the cap is judged on the encoded form.
	TemplateLogsMaxAnnotationBytes = 200 << 10
)

// TemplateLogTail is the annotation payload: the retained lines and the
// absolute index of Lines[0] in the build's full log stream. The base is
// what keeps a client's logsOffset cursor meaningful across tail rotation
// — without it, every dropped line shifts the slice the status endpoint
// serves.
type TemplateLogTail struct {
	Base  int      `json:"base"`
	Lines []string `json:"lines"`
}

// AppendTemplateLogTail appends with the line-count cap, the per-line
// truncation and the encoded-size cap: the tail rides a CRD annotation
// (256 KiB total, JSON-escaped), so the retained lines are trimmed from
// the head until the encoded tail fits. Returns the new base (the absolute
// index of the retained head) and the merged tail.
func AppendTemplateLogTail(base int, existing, lines []string) (int, []string) {
	for _, l := range lines {
		if len(l) > TemplateLogMaxLineBytes {
			l = l[:TemplateLogMaxLineBytes]
		}
		existing = append(existing, l)
	}
	if len(existing) > TemplateLogTailLines {
		dropped := len(existing) - TemplateLogTailLines
		existing = existing[dropped:]
		base += dropped
	}
	for len(existing) > 1 {
		encoded, _ := json.Marshal(TemplateLogTail{Base: base, Lines: existing})
		if len(encoded) <= TemplateLogsMaxAnnotationBytes {
			break
		}
		existing = existing[1:]
		base++
	}
	return base, existing
}

// EncodeTemplateLogs renders the log tail for the annotation.
func EncodeTemplateLogs(base int, lines []string) string {
	if lines == nil {
		lines = []string{}
	}
	b, _ := json.Marshal(TemplateLogTail{Base: base, Lines: lines})
	return string(b)
}

// DecodeTemplateLogs parses the log tail annotation, returning the absolute
// base index and the retained lines.
func DecodeTemplateLogs(s string) (int, []string) {
	if s == "" {
		return 0, nil
	}
	var tail TemplateLogTail
	if err := json.Unmarshal([]byte(s), &tail); err != nil {
		return 0, nil
	}
	return tail.Base, tail.Lines
}
