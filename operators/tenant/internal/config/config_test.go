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

package config

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/runtime/schema"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	bothPlans     = "plans:\n  free: {}\n  subscription: {}\n"
	exampleDomain = "example.test"
	alphaDomain   = "alpha.example.test"
)

// longDomain returns a valid DNS subdomain of exactly n characters.
func longDomain(n int) string {
	var labels []string
	for n > 0 {
		l := min(n, 63)
		labels = append(labels, strings.Repeat("a", l))
		n -= l + 1
	}
	d := strings.Join(labels, ".")
	return d
}

func TestParse(t *testing.T) {
	tests := []struct {
		name    string
		yaml    string
		want    Config
		wantErr []string
	}{
		{
			name: "defaults the root domain",
			yaml: bothPlans,
			want: Config{RootDomain: DefaultRootDomain, Plans: Plans{
				tlmv1alpha1.PlanFree: {}, tlmv1alpha1.PlanSubscription: {},
			}},
		},
		{
			name: "numbers become int64 or float64 at any depth",
			yaml: `rootDomain: example.test
plans:
  free:
    replicas: 1
    ratio: 0.5
    nested: {count: 3, list: [1, 2.5, "x", true]}
  subscription:
    replicas: 3
readinessKinds:
- group: widget.example.test
  kind: Widget
- kind: Gadget
`,
			want: Config{
				RootDomain: exampleDomain,
				Plans: Plans{
					tlmv1alpha1.PlanFree: {
						"replicas": int64(1), "ratio": 0.5,
						"nested": map[string]any{"count": int64(3), "list": []any{int64(1), 2.5, "x", true}},
					},
					tlmv1alpha1.PlanSubscription: {"replicas": int64(3)},
				},
				ReadinessKinds: []schema.GroupKind{{Group: "widget.example.test", Kind: "Widget"}, {Kind: "Gadget"}},
			},
		},
		{name: "invalid YAML", yaml: "plans: [", wantErr: []string{"parsing config"}},
		{name: "unknown field", yaml: bothPlans + "extra: 1\n", wantErr: []string{"parsing config", "extra"}},
		{name: "missing plans", yaml: "rootDomain: example.test\n",
			wantErr: []string{`missing plan "free"`, `missing plan "subscription"`}},
		{name: "unknown plan", yaml: bothPlans + "  gold: {}\n", wantErr: []string{`unknown plan "gold"`}},
		{name: "root domain not a DNS name", yaml: bothPlans + "rootDomain: Not_A_Domain\n",
			wantErr: []string{`rootDomain "Not_A_Domain"`}},
		{name: "root domain too long for a 63-character subdomain", yaml: bothPlans + "rootDomain: " + longDomain(190) + "\n",
			wantErr: []string{"a 63-character subdomain gives a 254-character host, over 253"}},
		{name: "readiness kind without kind", yaml: bothPlans + "readinessKinds:\n- group: widget.example.test\n",
			wantErr: []string{"readinessKinds[0]: kind is required"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got, err := Parse([]byte(tt.yaml))
			if len(tt.wantErr) > 0 {
				g.Expect(err).To(HaveOccurred())
				for _, s := range tt.wantErr {
					g.Expect(err.Error()).To(ContainSubstring(s))
				}
				return
			}
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(got).To(Equal(tt.want))
		})
	}
}

func TestParseRootDomainAtLimit(t *testing.T) {
	g := NewWithT(t)
	d := longDomain(189)
	g.Expect(d).To(HaveLen(189))
	c, err := Parse([]byte(bothPlans + "rootDomain: " + d + "\n"))
	g.Expect(err).NotTo(HaveOccurred())
	g.Expect(c.RootDomain).To(Equal(d))
}

func TestNormalize(t *testing.T) {
	tests := []struct {
		name string
		in   any
		want any
	}{
		{"integer", json.Number("42"), int64(42)},
		{"negative integer", json.Number("-7"), int64(-7)},
		{"float", json.Number("1.25"), 1.25},
		{"exponent", json.Number("1e3"), 1000.0},
		{"string untouched", "1", "1"},
		{"bool untouched", true, true},
		{"nested", map[string]any{"a": []any{json.Number("1"), map[string]any{"b": json.Number("2.5")}}},
			map[string]any{"a": []any{int64(1), map[string]any{"b": 2.5}}}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(Normalize(tt.in)).To(Equal(tt.want))
		})
	}
}

func writeFile(t *testing.T, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "config.yaml")
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestLoadFile(t *testing.T) {
	t.Run("reads and parses the file", func(t *testing.T) {
		g := NewWithT(t)
		c, err := LoadFile(writeFile(t, bothPlans+"rootDomain: example.test\n"))
		g.Expect(err).NotTo(HaveOccurred())
		g.Expect(c.RootDomain).To(Equal(exampleDomain))
	})
	t.Run("missing file", func(t *testing.T) {
		g := NewWithT(t)
		_, err := LoadFile(filepath.Join(t.TempDir(), "absent.yaml"))
		g.Expect(err).To(MatchError(ContainSubstring("reading config file")))
		g.Expect(err).To(MatchError(os.ErrNotExist))
	})
}

func TestOptionsLoad(t *testing.T) {
	tests := []struct {
		name     string
		file     string
		override string
		want     string
		wantErr  string
	}{
		{"file root domain", bothPlans + "rootDomain: example.test\n", "", exampleDomain, ""},
		{"flag overrides the file", bothPlans + "rootDomain: example.test\n", alphaDomain, alphaDomain, ""},
		{"flag overrides the default", bothPlans, "beta.example.test", "beta.example.test", ""},
		{"invalid override is rejected", bothPlans, "Bad_Domain", "", `rootDomain "Bad_Domain"`},
		{"file error is returned", "plans: {}\n", alphaDomain, "", `missing plan "free"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			c, err := Options{ConfigFile: writeFile(t, tt.file), RootDomain: tt.override}.Load()
			if tt.wantErr != "" {
				g.Expect(err).To(MatchError(ContainSubstring(tt.wantErr)))
				return
			}
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(c.RootDomain).To(Equal(tt.want))
		})
	}

	t.Run("missing file", func(t *testing.T) {
		_, err := Options{ConfigFile: filepath.Join(t.TempDir(), "absent.yaml")}.Load()
		NewWithT(t).Expect(err).To(MatchError(ContainSubstring("reading config file")))
	})

	t.Run("flag rescues an invalid file root domain", func(t *testing.T) {
		g := NewWithT(t)
		c, err := Options{ConfigFile: writeFile(t, bothPlans+"rootDomain: Bad_Domain\n"), RootDomain: exampleDomain}.Load()
		g.Expect(err).NotTo(HaveOccurred())
		g.Expect(c.RootDomain).To(Equal(exampleDomain))
	})
}

func TestValidate(t *testing.T) {
	g := NewWithT(t)
	c := Config{RootDomain: exampleDomain, Plans: Plans{tlmv1alpha1.PlanFree: {}, tlmv1alpha1.PlanSubscription: {}}}
	g.Expect(c.Validate()).To(Succeed())
	c.ReadinessKinds = []schema.GroupKind{{Kind: "Widget"}, {Group: "g"}}
	g.Expect(c.Validate()).To(MatchError(ContainSubstring("readinessKinds[1]")))
	g.Expect(c.Validate().Error()).NotTo(ContainSubstring("readinessKinds[0]"))
}
