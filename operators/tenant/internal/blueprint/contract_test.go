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

package blueprint

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	. "github.com/onsi/gomega"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	"sigs.k8s.io/yaml"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

// The contract fixtures are byte-for-byte copies of the app repository's blueprints, plan table,
// tenant fixtures and golden child specs (hack/sync-contract-fixtures.sh). The Go resolver must
// produce the same specs as the reference resolver that wrote the goldens.
const contractDir = "testdata/contract"

type fixtureTenant struct {
	Name     string `json:"name"`
	Plan     string `json:"plan"`
	Features map[string]struct {
		Enabled    *bool           `json:"enabled"`
		Parameters json.RawMessage `json:"parameters"`
	} `json:"features"`
}

func readYAML(t *testing.T, path string) any {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	js, err := yaml.YAMLToJSON(data)
	if err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	dec := json.NewDecoder(bytes.NewReader(js))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	return config.Normalize(v)
}

func loadContract(t *testing.T) (map[string]*tlmv1alpha1.ServiceBlueprint, config.Plans, map[string]*tlmv1alpha1.Tenant) {
	t.Helper()
	files, err := filepath.Glob(filepath.Join(contractDir, "blueprints", "*.yaml"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no contract blueprints under %s; run hack/sync-contract-fixtures.sh", contractDir)
	}
	catalog := map[string]*tlmv1alpha1.ServiceBlueprint{}
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		bp := &tlmv1alpha1.ServiceBlueprint{}
		if err := yaml.UnmarshalStrict(data, bp); err != nil {
			t.Fatalf("%s: %v", f, err)
		}
		catalog[bp.Name] = bp
	}

	plans := config.Plans{}
	for name, values := range readYAML(t, filepath.Join(contractDir, "plans.yaml")).(map[string]any) {
		plans[tlmv1alpha1.Plan(name)] = values.(map[string]any)
	}

	data, err := os.ReadFile(filepath.Join(contractDir, "tenants.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var raw map[string]fixtureTenant
	if err := yaml.UnmarshalStrict(data, &raw); err != nil {
		t.Fatal(err)
	}
	tenants := map[string]*tlmv1alpha1.Tenant{}
	for fixture, ft := range raw {
		tn := &tlmv1alpha1.Tenant{}
		tn.Name = ft.Name
		tn.Spec.Plan = tlmv1alpha1.Plan(ft.Plan)
		tn.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{}
		for key, f := range ft.Features {
			fs := tlmv1alpha1.FeatureSpec{Enabled: f.Enabled}
			if len(f.Parameters) > 0 {
				fs.Parameters = &apiextensionsv1.JSON{Raw: f.Parameters}
			}
			tn.Spec.Features[key] = fs
		}
		tenants[fixture] = tn
	}
	return catalog, plans, tenants
}

func TestContractGoldens(t *testing.T) {
	catalog, plans, tenants := loadContract(t)

	goldenFiles, err := filepath.Glob(filepath.Join(contractDir, "golden", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	goldens := make([]string, 0, len(goldenFiles))
	for _, f := range goldenFiles {
		goldens = append(goldens, strings.TrimSuffix(filepath.Base(f), ".yaml"))
	}
	slices.Sort(goldens)

	var resolved []string
	for fixture, tn := range tenants {
		for name, bp := range catalog {
			ok, err := Applies(bp, tn)
			if err != nil {
				t.Fatalf("%s/%s: %v", name, fixture, err)
			}
			if !ok {
				continue
			}
			key := name + "-" + fixture
			resolved = append(resolved, key)
			t.Run(key, func(t *testing.T) {
				g := NewWithT(t)
				spec, err := Values(bp, ValueContext{TenantName: tn.Name, PlanValues: plans[tn.Spec.Plan], Features: tn.Spec.Features, Blueprints: catalog})
				g.Expect(err).NotTo(HaveOccurred())
				path := filepath.Join(contractDir, "golden", key+".yaml")
				if _, err := os.Stat(path); err != nil {
					t.Fatalf("no golden %s for an applicable pair", path)
				}
				g.Expect(spec).To(Equal(readYAML(t, path)))
			})
		}
	}
	slices.Sort(resolved)
	NewWithT(t).Expect(resolved).To(Equal(goldens), "applicable (blueprint, fixture) pairs must equal the golden files")
}

func TestOperatorConfigPlansMatchContract(t *testing.T) {
	g := NewWithT(t)
	_, plans, _ := loadContract(t)

	data, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "config", "tenant", "operator-config.yaml"))
	g.Expect(err).NotTo(HaveOccurred())
	var cm struct {
		Data map[string]string `json:"data"`
	}
	g.Expect(yaml.Unmarshal(data, &cm)).To(Succeed())
	cfg, err := config.Parse([]byte(cm.Data["config.yaml"]))
	g.Expect(err).NotTo(HaveOccurred())
	g.Expect(cfg.Plans).To(Equal(plans))
	g.Expect(cfg.RootDomain).To(Equal(config.DefaultRootDomain))
}

// contractSources maps each copied file to its path in the app repository.
func contractSources(t *testing.T, dir string) map[string]string {
	t.Helper()
	out := map[string]string{
		"plans.yaml":   filepath.Join("tests", "blueprints", "plans.yaml"),
		"tenants.yaml": filepath.Join("tests", "blueprints", "tenants.yaml"),
	}
	for _, pattern := range []struct{ glob, local string }{
		{filepath.Join(dir, "blueprints", "*.yaml"), "blueprints"},
		{filepath.Join(dir, "tests", "blueprints", "golden", "*.yaml"), "golden"},
	} {
		files, err := filepath.Glob(pattern.glob)
		if err != nil {
			t.Fatal(err)
		}
		for _, f := range files {
			rel, err := filepath.Rel(dir, f)
			if err != nil {
				t.Fatal(err)
			}
			out[filepath.Join(pattern.local, filepath.Base(f))] = rel
		}
	}
	return out
}

func TestContractFixturesMatchSource(t *testing.T) {
	dir := os.Getenv("NEXUS_DIR")
	if dir == "" {
		t.Skip("NEXUS_DIR is not set; set it to an app checkout to check the contract fixtures for drift")
	}
	if !filepath.IsAbs(dir) {
		// make test runs from the repository root, go test from this package.
		if root, err := filepath.Abs(filepath.Join("..", "..", "..", "..", dir)); err == nil {
			if _, err := os.Stat(root); err == nil {
				dir = root
			}
		}
	}
	const hint = "run hack/sync-contract-fixtures.sh"
	sources := contractSources(t, dir)

	var local []string
	err := filepath.WalkDir(contractDir, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() || d.Name() == "SOURCE" {
			return err
		}
		rel, err := filepath.Rel(contractDir, p)
		local = append(local, rel)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, rel := range local {
		if _, ok := sources[rel]; !ok {
			t.Errorf("%s is not in %s; %s", rel, dir, hint)
		}
	}
	for rel, src := range sources {
		want, err := os.ReadFile(filepath.Join(dir, src))
		if err != nil {
			t.Errorf("%s: %v; %s", src, err, hint)
			continue
		}
		got, err := os.ReadFile(filepath.Join(contractDir, rel))
		if err != nil {
			t.Errorf("%s is missing; %s", rel, hint)
			continue
		}
		if !bytes.Equal(got, want) {
			t.Errorf("%s differs from %s; %s", rel, filepath.Join(dir, src), hint)
		}
	}
}
