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

package webhook

import (
	"os"
	"path/filepath"
	"slices"
	"strings"

	. "github.com/onsi/gomega"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	"sigs.k8s.io/yaml"
)

// webhookOnlyRules are the CEL rules the webhook repeats. The API server runs CEL before validating
// webhooks, so the suite drops them to show that each webhook rule denies on its own.
var webhookOnlyRules = []string{
	"oldSelf.status.adminProvisioned",       // T-admin-frozen
	"self.metadata.name.startsWith('tlm-')", // B-reserved-name
	"self.endsWith('-tls')",                 // B-generated-secret-name
}

// crdsWithoutWebhookRules reads the generated CRDs and removes webhookOnlyRules, failing if one
// of them is missing, so the list can't go stale.
func crdsWithoutWebhookRules(dir string) []*apiextensionsv1.CustomResourceDefinition {
	entries, err := os.ReadDir(dir)
	Expect(err).NotTo(HaveOccurred())
	found := map[string]bool{}
	out := make([]*apiextensionsv1.CustomResourceDefinition, 0, len(entries))
	for _, e := range entries {
		raw, err := os.ReadFile(filepath.Join(dir, e.Name()))
		Expect(err).NotTo(HaveOccurred())
		crd := &apiextensionsv1.CustomResourceDefinition{}
		Expect(yaml.Unmarshal(raw, crd)).To(Succeed())
		for i := range crd.Spec.Versions {
			if s := crd.Spec.Versions[i].Schema; s != nil {
				stripRules(s.OpenAPIV3Schema, found)
			}
		}
		out = append(out, crd)
	}
	for _, r := range webhookOnlyRules {
		Expect(found).To(HaveKey(r), "no CRD has the rule %q any more", r)
	}
	return out
}

func stripRules(s *apiextensionsv1.JSONSchemaProps, found map[string]bool) {
	if s == nil {
		return
	}
	s.XValidations = slices.DeleteFunc(s.XValidations, func(v apiextensionsv1.ValidationRule) bool {
		for _, r := range webhookOnlyRules {
			if strings.Contains(v.Rule, r) {
				found[r] = true
				return true
			}
		}
		return false
	})
	for k, p := range s.Properties {
		stripRules(&p, found)
		s.Properties[k] = p
	}
	if s.Items != nil {
		stripRules(s.Items.Schema, found)
	}
	if s.AdditionalProperties != nil {
		stripRules(s.AdditionalProperties.Schema, found)
	}
}
