/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package onboarding

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"sigs.k8s.io/yaml"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// TestClientCertificateIdentity pins the deployed client certificate to the exported identity, and
// the identity to a name no blueprint or tenant service certificate can carry.
func TestClientCertificateIdentity(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "config", "tenant", "client-certificate.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var cert struct {
		Spec struct {
			DNSNames []string `json:"dnsNames"`
			Usages   []string `json:"usages"`
		} `json:"spec"`
	}
	if err := yaml.Unmarshal(raw, &cert); err != nil {
		t.Fatal(err)
	}
	if len(cert.Spec.DNSNames) != 1 || cert.Spec.DNSNames[0] != tlmv1alpha1.TenantOperatorClientIdentity {
		t.Errorf("dnsNames %q, want only %q", cert.Spec.DNSNames, tlmv1alpha1.TenantOperatorClientIdentity)
	}
	id := tlmv1alpha1.TenantOperatorClientIdentity
	first, rest, dotted := strings.Cut(id, ".")
	if !dotted {
		t.Fatalf("%q has no dot, so a blueprint could be named after it", id)
	}
	if !tlmv1alpha1.IsReservedServiceName(first) {
		t.Errorf("%q is not a reserved blueprint name", first)
	}
	if strings.HasPrefix(rest, "tenant-") {
		t.Errorf("%q is inside a tenant namespace", id)
	}
}
