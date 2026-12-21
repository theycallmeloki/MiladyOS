// Command ax-registry-credprovider is a kubelet-style image credential provider
// for atelet. It reads the mounted dockerconfigjson pull secret and returns
// Basic credentials for the configured private registry.
//
// It is deliberately self-contained and static so it can be installed from a
// scratch image into atelet's distroless container filesystem via an init
// container.
package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const defaultSecretPath = "/etc/registry-auth/.dockerconfigjson"

type dockerConfig struct {
	Auths map[string]struct {
		Auth     string `json:"auth"`
		Username string `json:"username"`
		Password string `json:"password"`
	} `json:"auths"`
}

type request struct {
	Image string `json:"image"`
}

type authConfig struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

type response struct {
	APIVersion   string                `json:"apiVersion"`
	Kind         string                `json:"kind"`
	CacheKeyType string                `json:"cacheKeyType"`
	Auth         map[string]authConfig `json:"auth"`
}

func main() {
	if len(os.Args) == 3 && os.Args[1] == "--install" {
		installSelf(os.Args[2])
		return
	}
	runProvider()
}

func installSelf(destination string) {
	self, err := os.Executable()
	if err != nil {
		fail(err)
	}
	data, err := os.ReadFile(self)
	if err != nil {
		fail(err)
	}
	if err := os.MkdirAll(filepath.Dir(destination), 0o755); err != nil {
		fail(err)
	}
	if err := os.WriteFile(destination, data, 0o755); err != nil {
		fail(err)
	}
}

func runProvider() {
	var req request
	_ = json.NewDecoder(os.Stdin).Decode(&req)
	host := req.Image
	if i := strings.IndexByte(host, '/'); i >= 0 {
		host = host[:i]
	}
	secretPath := os.Getenv("REGISTRY_PULL_SECRET")
	if secretPath == "" {
		secretPath = defaultSecretPath
	}
	raw, err := os.ReadFile(secretPath)
	if err != nil {
		fail(err)
	}
	var cfg dockerConfig
	if err := json.Unmarshal(raw, &cfg); err != nil {
		fail(err)
	}
	entry, ok := cfg.Auths[host]
	if !ok {
		fail(fmt.Errorf("no credentials for registry %q", host))
	}
	auth := authConfig{Username: entry.Username, Password: entry.Password}
	if auth.Username == "" || auth.Password == "" {
		decoded, err := base64.StdEncoding.DecodeString(entry.Auth)
		if err != nil {
			fail(err)
		}
		parts := strings.SplitN(string(decoded), ":", 2)
		if len(parts) != 2 {
			fail(fmt.Errorf("invalid auth entry for registry %q", host))
		}
		auth.Username, auth.Password = parts[0], parts[1]
	}
	if auth.Username == "" || auth.Password == "" {
		fail(fmt.Errorf("empty credentials for registry %q", host))
	}
	if err := json.NewEncoder(os.Stdout).Encode(response{
		APIVersion:   "credentialprovider.kubelet.k8s.io/v1",
		Kind:         "CredentialProviderResponse",
		CacheKeyType: "Registry",
		Auth:         map[string]authConfig{host: auth},
	}); err != nil {
		fail(err)
	}
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
