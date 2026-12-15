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
	"testing"

	. "github.com/onsi/gomega"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

const (
	gadget       = "gadget"
	delta        = "delta"
	ghost        = "ghost"
	eps          = "eps"
	zeta         = "zeta"
	emptyFeature = "empty"
	keyPrefix    = "k: "
	pathAB       = "a.b"
)

func mapping(m map[string]string) *tlmv1alpha1.ServiceBlueprint {
	b := &tlmv1alpha1.ServiceBlueprint{}
	b.Name = widget
	b.Spec.ValueMapping = m
	return b
}

func withParams(b *tlmv1alpha1.ServiceBlueprint, def tlmv1alpha1.DefaultEnablement, params map[string]string) *tlmv1alpha1.ServiceBlueprint {
	b.Spec.DefaultEnablement = def
	if params != nil {
		b.Spec.Parameters = map[string]tlmv1alpha1.ParameterSpec{}
		for k, raw := range params {
			p := tlmv1alpha1.ParameterSpec{Type: "integer"}
			if raw != "" {
				p.Default = &apiextensionsv1.JSON{Raw: []byte(raw)}
			}
			b.Spec.Parameters[k] = p
		}
	}
	return b
}

func rawParams(s string) *apiextensionsv1.JSON { return &apiextensionsv1.JSON{Raw: []byte(s)} }

func valueContext(t *testing.T) ValueContext {
	t.Helper()
	c, err := config.Parse([]byte(`plans:
  free:
    replicas: 2
    ratio: 0.5
    tier: bronze
    limits: {cpu: 1, list: [1, 2]}
  subscription: {}
`))
	if err != nil {
		t.Fatal(err)
	}
	return ValueContext{
		TenantName: alpha,
		PlanValues: c.Plans[tlmv1alpha1.PlanFree],
		Features: map[string]tlmv1alpha1.FeatureSpec{
			widget:       {Parameters: rawParams(`{"size": 5, "label": "big", "obj": {"n": 1.5}}`)},
			"on":         {Enabled: new(true)},
			"off":        {Enabled: new(false)},
			"bare":       {},
			"optin":      {Enabled: new(true)},
			"badjs":      {Parameters: rawParams(`{`)},
			"array":      {Parameters: rawParams(`[1]`)},
			emptyFeature: {Parameters: rawParams(``)},
		},
		Blueprints: map[string]*tlmv1alpha1.ServiceBlueprint{
			widget:       withParams(mapping(nil), tlmv1alpha1.DefaultEnablementOptIn, map[string]string{"size": "1", "depth": "7", "nodefault": ""}),
			gadget:       withParams(mapping(nil), tlmv1alpha1.DefaultEnablementOptOut, map[string]string{"ratio": "0.25", "broken": "{"}),
			"optin":      withParams(mapping(nil), tlmv1alpha1.DefaultEnablementOptIn, nil),
			emptyFeature: withParams(mapping(nil), tlmv1alpha1.DefaultEnablementOptIn, map[string]string{"size": "3"}),
		},
	}
}

func TestValues(t *testing.T) {
	tests := []struct {
		name    string
		mapping map[string]string
		want    map[string]any
		wantErr []string
	}{
		{"empty mapping", nil, map[string]any{}, nil},
		{"literal strings", map[string]string{"a": "hello", "b": "planet", "c": "featuresx", "d": "3"},
			map[string]any{"a": "hello", "b": "planet", "c": "featuresx", "d": "3"}, nil},
		{"tenant name", map[string]string{"meta.name": "tenant.name"}, map[string]any{"meta": map[string]any{"name": alpha}}, nil},
		{"plan values keep their type", map[string]string{"r": "plan.replicas", "x": "plan.ratio", "s": "plan.tier", "l": "plan.limits"},
			map[string]any{"r": int64(2), "x": 0.5, "s": "bronze", "l": map[string]any{"cpu": int64(1), "list": []any{int64(1), int64(2)}}}, nil},
		{"nested paths share parents", map[string]string{"a.b.c": "plan.replicas", "a.b.d": "tenant.name", "a.e": "lit"},
			map[string]any{"a": map[string]any{"b": map[string]any{"c": int64(2), "d": alpha}, "e": "lit"}}, nil},
		{"parameter from tenant", map[string]string{"s": "features.widget.parameters.size", "l": "features.widget.parameters.label",
			"o": "features.widget.parameters.obj"},
			map[string]any{"s": int64(5), "l": "big", "o": map[string]any{"n": 1.5}}, nil},
		{"parameter default from blueprint", map[string]string{"d": "features.widget.parameters.depth", "r": "features.gadget.parameters.ratio"},
			map[string]any{"d": int64(7), "r": 0.25}, nil},
		{"empty tenant parameters fall back to default", map[string]string{"s": "features.empty.parameters.size"},
			map[string]any{"s": int64(3)}, nil},
		{"enabled of optIn blueprint unset", map[string]string{"e": "features.widget.enabled"}, map[string]any{"e": false}, nil},
		{"enabled of optOut blueprint unset", map[string]string{"e": "features.gadget.enabled"}, map[string]any{"e": true}, nil},
		{"enabled of optIn blueprint set", map[string]string{"e": "features.optin.enabled"}, map[string]any{"e": true}, nil},
		{"enabled of non-blueprint set", map[string]string{"a": "features.on.enabled", "b": "features.off.enabled"},
			map[string]any{"a": true, "b": false}, nil},
		{"enabled of non-blueprint unset", map[string]string{"a": "features.ghost.enabled", "b": "features.bare.enabled"},
			map[string]any{"a": false, "b": false}, nil},

		{"unknown tenant reference", map[string]string{"k": "tenant.uid"}, nil, []string{keyPrefix, `unknown reference "tenant.uid"`}},
		{"unknown plan depth", map[string]string{"k": "plan.limits.cpu"}, nil, []string{`unknown reference "plan.limits.cpu"`}},
		{"unknown features form", map[string]string{"k": "features.widget"}, nil, []string{`unknown reference "features.widget"`}},
		{"unknown features field", map[string]string{"k": "features.widget.colour"}, nil, []string{`unknown reference`}},
		{"missing plan key", map[string]string{"k": "plan.storage"}, nil, []string{keyPrefix, `plan has no key "storage"`}},
		{"missing parameter without default", map[string]string{"k": "features.widget.parameters.nodefault"}, nil,
			[]string{"parameter widget.nodefault is not set and has no default"}},
		{"missing parameter not in schema", map[string]string{"k": "features.gadget.parameters.colour"}, nil,
			[]string{"parameter gadget.colour is not set and has no default"}},
		{"parameter on non-blueprint feature", map[string]string{"k": "features.on.parameters.size"}, nil,
			[]string{`parameter on.size is not set and "on" is not a blueprint`}},
		{"tenant parameters not JSON", map[string]string{"k": "features.badjs.parameters.size"}, nil,
			[]string{"features.badjs.parameters: "}},
		{"tenant parameters not an object", map[string]string{"k": "features.array.parameters.size"}, nil,
			[]string{"features.array.parameters is not an object"}},
		{"blueprint default not JSON", map[string]string{"k": "features.gadget.parameters.broken"}, nil, []string{keyPrefix}},
		{"collision a and a.b", map[string]string{"a": "x", pathAB: "y"}, nil,
			[]string{`key "a.b" collides with another key "a"`}},
		{"collision a.b and a.b.c", map[string]string{pathAB: "x", "a.b.c": "y", "z": "w"}, nil,
			[]string{`key "a.b.c" collides with another key "a.b"`}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got, err := Values(mapping(tt.mapping), valueContext(t))
			if len(tt.wantErr) > 0 {
				g.Expect(err).To(HaveOccurred())
				g.Expect(got).To(BeNil())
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

func TestValuesCollisionError(t *testing.T) {
	_, err := Values(mapping(map[string]string{"a": "x", pathAB: "y"}), valueContext(t))
	NewWithT(t).Expect(err).To(MatchError(errPathCollision))
}

func TestValuesDeepCopiesPlanValues(t *testing.T) {
	g := NewWithT(t)
	vc := valueContext(t)
	got, err := Values(mapping(map[string]string{"l": "plan.limits"}), vc)
	g.Expect(err).NotTo(HaveOccurred())

	limits := got["l"].(map[string]any)
	limits["cpu"] = int64(99)
	limits["list"].([]any)[0] = "changed"
	limits["new"] = true

	g.Expect(vc.PlanValues["limits"]).To(Equal(map[string]any{"cpu": int64(1), "list": []any{int64(1), int64(2)}}))
}
