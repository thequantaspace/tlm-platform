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

package ingress

import (
	"os"
	"path/filepath"
	"testing"

	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/yaml"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/blueprint"
)

type expectedRule struct {
	Type    string `json:"type"`
	Path    string `json:"path"`
	Service string `json:"service"`
	Port    int64  `json:"port"`
}

// TestDefaultCatalogRoutes builds the routes from the copied default catalog and checks them against
// the hand-written route table, so the route contract holds without a cluster. Each
// blueprint's route holds that blueprint's rows, in table order.
func TestDefaultCatalogRoutes(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("testdata", "default-catalog-routes.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var table struct {
		Cases []struct {
			Name   string         `json:"name"`
			Plan   string         `json:"plan"`
			Enable []string       `json:"enable"`
			Rules  []expectedRule `json:"rules"`
		} `json:"cases"`
	}
	if err := yaml.UnmarshalStrict(data, &table); err != nil {
		t.Fatal(err)
	}
	files, err := filepath.Glob(filepath.Join("..", "blueprint", "testdata", "contract", "blueprints", "*.yaml"))
	if err != nil || len(files) == 0 {
		t.Fatal("no contract blueprints; run hack/sync-contract-fixtures.sh")
	}
	catalog := make([]*tlmv1alpha1.ServiceBlueprint, 0, len(files))
	for _, f := range files {
		raw, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		bp := &tlmv1alpha1.ServiceBlueprint{}
		if err := yaml.UnmarshalStrict(raw, bp); err != nil {
			t.Fatalf("%s: %v", f, err)
		}
		catalog = append(catalog, bp)
	}

	for _, tc := range table.Cases {
		t.Run(tc.Name, func(t *testing.T) {
			g := NewWithT(t)
			tn := &tlmv1alpha1.Tenant{}
			tn.Name = "t1"
			tn.Spec.Plan = tlmv1alpha1.Plan(tc.Plan)
			tn.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{}
			for _, f := range tc.Enable {
				on := true
				tn.Spec.Features[f] = tlmv1alpha1.FeatureSpec{Enabled: &on}
			}
			var svcs []RoutedService
			for _, bp := range catalog {
				ok, err := blueprint.Applies(bp, tn)
				g.Expect(err).NotTo(HaveOccurred())
				if ok && len(bp.Spec.Ingress) > 0 {
					svcs = append(svcs, RoutedService{Blueprint: bp.Name, Paths: bp.Spec.Ingress})
				}
			}
			routes, conflicts := HTTPRoutes(owner, tenantNS, host, gw, svcs, labelsFor)
			g.Expect(conflicts).To(BeEmpty())
			got := map[string][]expectedRule{}
			for _, route := range routes {
				rules, _, _ := unstructured.NestedSlice(route.Object, "spec", "rules")
				for _, r := range rules {
					m := r.(map[string]any)
					match := m["matches"].([]any)[0].(map[string]any)["path"].(map[string]any)
					backend := m["backendRefs"].([]any)[0].(map[string]any)
					g.Expect(backend[nameKey]).To(Equal(route.GetName()), "a route only points at its own blueprint")
					got[route.GetName()] = append(got[route.GetName()], expectedRule{
						Type: match["type"].(string), Path: match["value"].(string),
						Service: backend[nameKey].(string), Port: backend["port"].(int64),
					})
				}
			}
			want := map[string][]expectedRule{}
			for _, r := range tc.Rules {
				want[r.Service] = append(want[r.Service], r)
			}
			g.Expect(got).To(Equal(want))
		})
	}
}
