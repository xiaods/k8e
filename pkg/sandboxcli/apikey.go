package sandboxcli

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/urfave/cli"
	"github.com/xiaods/k8e/pkg/sandbox/apikey"
	"github.com/xiaods/k8e/pkg/sandboxmatrix/config"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/clientcmd"
)

const apiKeySecretName = "sandbox-apikeys"

// sandboxNamespace resolves the namespace api-key management reads/writes so it
// matches the server-side --sandbox-namespace / SandboxConfig.Namespace. The
// K8E_SANDBOX_NAMESPACE env override wins; otherwise the shared default.
func sandboxNamespace() string {
	if ns := strings.TrimSpace(os.Getenv("K8E_SANDBOX_NAMESPACE")); ns != "" {
		return ns
	}
	return config.DefaultSandboxNamespace
}

func readAPIKeys() (map[string]apikey.Record, error) {
	k8s, err := newK8sClient()
	if err != nil {
		return nil, fmt.Errorf("kubeconfig required for api-key management: %w", err)
	}
	secret, err := k8s.CoreV1().Secrets(sandboxNamespace()).Get(context.Background(), apiKeySecretName, metav1.GetOptions{})
	if err != nil {
		return map[string]apikey.Record{}, nil // secret not created yet — first key
	}
	data, ok := secret.Data["keys.json"]
	if !ok {
		return nil, fmt.Errorf("api-key secret corrupted: missing keys.json")
	}
	store, err := apikey.Parse(data)
	if err != nil {
		return nil, fmt.Errorf("api-key secret corrupted: %w", err)
	}
	if store == nil {
		store = map[string]apikey.Record{}
	}
	return store, nil
}

func writeAPIKeys(store map[string]apikey.Record) error {
	k8s, err := newK8sClient()
	if err != nil {
		return err
	}
	data, err := apikey.Encode(store)
	if err != nil {
		return err
	}
	secret := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Name: apiKeySecretName, Namespace: sandboxNamespace()},
		Data:       map[string][]byte{"keys.json": data},
	}
	// try update first, create if not found
	_, err = k8s.CoreV1().Secrets(sandboxNamespace()).Update(context.Background(), secret, metav1.UpdateOptions{})
	if err != nil {
		_, err = k8s.CoreV1().Secrets(sandboxNamespace()).Create(context.Background(), secret, metav1.CreateOptions{})
	}
	return err
}

// generateAPIKey returns a 64-character lowercase hex token (32 random
// bytes). It is deliberately hex-only (no "k8e-" prefix): clients validate
// the key as /^e2b_[0-9a-f]+$/ after prefixing "e2b_", so the format is
// fixed — the sandbox-apikeys Secret (gRPC gateway login) and every client
// (CLI, MCP, SDKs) use the same "e2b_"+key wire form. The prefix is a
// historical name, kept for zero-breakage; the server strips it.
func generateAPIKey() string {
	b := make([]byte, 32)
	rand.Read(b) //nolint:errcheck
	return hex.EncodeToString(b)
}

var cachedK8sClient kubernetes.Interface

func newK8sClient() (kubernetes.Interface, error) {
	if cachedK8sClient != nil {
		return cachedK8sClient, nil
	}
	kc := os.Getenv("KUBECONFIG")
	if kc == "" {
		if home, _ := os.UserHomeDir(); home != "" {
			kc = home + "/.kube/config"
		}
	}
	if kc == "" {
		kc = "/etc/k8e/k8e.yaml"
	}
	cfg, err := clientcmd.BuildConfigFromFlags("", kc)
	if err != nil {
		return nil, err
	}
	cachedK8sClient, err = kubernetes.NewForConfig(cfg)
	return cachedK8sClient, err
}

// ── ApiKeyCommand ──────────────────────────────────────────────────────────

func ApiKeyCommand() cli.Command {
	return cli.Command{
		Name:  "api-key",
		Usage: "Manage sandbox API keys for remote cluster access",
		Subcommands: []cli.Command{
			apiKeyCreateCommand(),
			apiKeyListCommand(),
			apiKeyDeleteCommand(),
		},
	}
}

func apiKeyCreateCommand() cli.Command {
	return cli.Command{
		Name:      "create",
		Usage:     "Create a new API key (default TTL 30 days). JSON includes key (bare hex) and e2b_key (the prefixed wire form; legacy name)",
		ArgsUsage: "<name>",
		Flags: []cli.Flag{
			cli.StringFlag{
				Name:  "ttl",
				Value: "30d",
				Usage: "Key lifetime: 30d (default), 90d, 720h, or never",
			},
			cli.StringFlag{
				Name:  "tenant",
				Usage: "Bind this key to a tenant: the gateway only lets it create and reach sessions in that tenant. Empty (default) keeps the legacy shared-credential behaviour",
			},
		},
		Action: func(ctx *cli.Context) error {
			name := ctx.Args().First()
			if name == "" {
				return printErrorExit("usage: k8e sandbox-apikey create <name> [--ttl 30d|never] [--tenant <id>]", 1)
			}
			ttlDays, never, err := apikey.ParseTTL(ctx.String("ttl"))
			if err != nil {
				return printErrorExit(err.Error(), 1)
			}
			store, err := readAPIKeys()
			if err != nil {
				return printErrorExit(err.Error(), 1)
			}
			if _, exists := store[name]; exists {
				return printErrorExit("api-key '"+name+"' already exists", 1)
			}
			key := generateAPIKey()
			rec := apikey.NewRecordWithTenant(key, strings.TrimSpace(ctx.String("tenant")), ttlDays, never, time.Now())
			store[name] = rec
			if err := writeAPIKeys(store); err != nil {
				return printErrorExit("write api-key: "+err.Error(), 2)
			}
			out := map[string]any{
				"name":       name,
				"key":        key,
				"e2b_key":    "e2b_" + key, // prefixed wire form (legacy name; the server strips the prefix)
				"tenant":     rec.Tenant,
				"ttl_days":   rec.TTLDays,
				"created_at": rec.CreatedAt.UTC().Format(time.RFC3339),
			}
			if rec.ExpiresAt != nil {
				out["expires_at"] = rec.ExpiresAt.UTC().Format(time.RFC3339)
			} else {
				out["expires_at"] = nil
				out["ttl_days"] = nil
			}
			printJSON(out)
			printMCPConfig(ctx, key)
			return nil
		},
	}
}

// printMCPConfig emits the copy-pasteable MCP client config block (KIP-30
// M3.4) to stdout after the key JSON, when an MCP URL can be resolved. Silently
// skipped otherwise: a guessed URL in a paste-ready block is worse than none.
func printMCPConfig(ctx *cli.Context, key string) {
	resolved, err := ResolveConn(ctx.GlobalString("endpoint"), "", ctx.GlobalString("profile"), "")
	if err != nil || resolved == nil {
		return
	}
	block := mcpConfigBlock(ctx, resolved.Endpoint, key)
	if block == nil {
		return
	}
	fmt.Println("mcp client config:")
	printJSON(block)
}

func apiKeyListCommand() cli.Command {
	return cli.Command{
		Name:  "list",
		Usage: "List API keys (names + expiry; secrets are not shown)",
		Action: func(ctx *cli.Context) error {
			store, err := readAPIKeys()
			if err != nil {
				return printErrorExit(err.Error(), 1)
			}
			now := time.Now()
			items := make([]map[string]any, 0, len(store))
			for name, rec := range store {
				item := map[string]any{
					"name":    name,
					"expired": rec.Expired(now),
				}
				if rec.Tenant != "" {
					item["tenant"] = rec.Tenant
				}
				if !rec.CreatedAt.IsZero() {
					item["created_at"] = rec.CreatedAt.UTC().Format(time.RFC3339)
				}
				if rec.ExpiresAt != nil {
					item["expires_at"] = rec.ExpiresAt.UTC().Format(time.RFC3339)
					item["ttl_days"] = rec.TTLDays
				}
				items = append(items, item)
			}
			printJSON(map[string]any{"keys": items})
			// KIP-30 M3.4: list prints the config block too — reconnecting a
			// client later needs the same paste-ready snippet.
			if len(items) > 0 {
				if first, ok := items[0]["name"].(string); ok {
					if rec, ok := store[first]; ok && !rec.Expired(now) {
						printMCPConfig(ctx, rec.Key)
					}
				}
			}
			return nil
		},
	}
}

func apiKeyDeleteCommand() cli.Command {
	return cli.Command{
		Name:      "delete",
		Usage:     "Delete an API key",
		ArgsUsage: "<name>",
		Action: func(ctx *cli.Context) error {
			name := ctx.Args().First()
			if name == "" {
				return printErrorExit("usage: k8e sandbox-apikey delete <name>", 1)
			}
			store, err := readAPIKeys()
			if err != nil {
				return printErrorExit(err.Error(), 1)
			}
			if _, exists := store[name]; !exists {
				return printErrorExit("api-key '"+name+"' not found", 1)
			}
			delete(store, name)
			if err := writeAPIKeys(store); err != nil {
				return printErrorExit("write api-key: "+err.Error(), 2)
			}
			printJSON(map[string]any{"ok": true, "name": name})
			return nil
		},
	}
}
