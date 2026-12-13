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

package readiness

import (
	"testing"

	. "github.com/onsi/gomega"
)

const (
	releaseNS  = "tenant-alpha"
	appsV1     = "apps/v1"
	widgetName = "widget"
)

func TestReleaseObjects(t *testing.T) {
	tests := []struct {
		name     string
		manifest string
		want     []ObjectRef
		wantErr  string
	}{
		{"empty manifest", "", nil, ""},
		{"multi-doc with default namespace", `
apiVersion: apps/v1
kind: Deployment
metadata:
  name: widget
---
apiVersion: v1
kind: Service
metadata:
  name: widget
  namespace: tenant-alpha
`, []ObjectRef{
			{APIVersion: appsV1, Kind: "Deployment", Namespace: releaseNS, Name: widgetName},
			{APIVersion: "v1", Kind: "Service", Namespace: releaseNS, Name: widgetName},
		}, ""},
		{"empty and comment-only docs skipped", `---
---
# Source: widget/templates/nothing.yaml
---
apiVersion: v1
kind: ConfigMap
metadata: {name: gadget}
---
`, []ObjectRef{{APIVersion: "v1", Kind: "ConfigMap", Namespace: releaseNS, Name: "gadget"}}, ""},
		{"other namespace skipped", `apiVersion: v1
kind: ConfigMap
metadata: {name: gadget, namespace: elsewhere}
---
apiVersion: v1
kind: Secret
metadata: {name: widget}
`, []ObjectRef{{APIVersion: "v1", Kind: "Secret", Namespace: releaseNS, Name: widgetName}}, ""},
		{"missing name", "apiVersion: v1\nkind: ConfigMap\nmetadata: {}\n", nil,
			"document 1: object without apiVersion, kind or metadata.name"},
		{"missing kind", "---\n# c\n---\napiVersion: v1\nmetadata: {name: x}\n", nil,
			"document 2: object without apiVersion, kind or metadata.name"},
		{"missing apiVersion", "kind: ConfigMap\nmetadata: {name: x}\n", nil, "object without apiVersion"},
		{"list document", "- apiVersion: v1\n", nil, "document 1: not a YAML object stream"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got, err := ReleaseObjects(tt.manifest, releaseNS)
			if tt.wantErr != "" {
				g.Expect(err).To(MatchError(ContainSubstring(tt.wantErr)))
				g.Expect(got).To(BeNil())
				return
			}
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(got).To(Equal(tt.want))
		})
	}
}

func TestReleaseObjectsErrorDoesNotQuoteManifest(t *testing.T) {
	const secret = "s3cr3t-token-value"
	manifests := []string{
		"apiVersion: v1\nkind: Secret\nmetadata: {name: x}\n---\nkind: Secret\nstringData: {key: " + secret + "\n  bad: [\n",
		"apiVersion: v1\nkind: [" + secret + "\n",
		"\t" + secret + ": :\n",
	}
	for _, m := range manifests {
		g := NewWithT(t)
		_, err := ReleaseObjects(m, releaseNS)
		g.Expect(err).To(MatchError(errManifest))
		g.Expect(err.Error()).NotTo(ContainSubstring(secret))
		g.Expect(err.Error()).NotTo(ContainSubstring("Secret"))
	}
}
