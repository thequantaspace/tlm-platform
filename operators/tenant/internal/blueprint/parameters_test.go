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

	"k8s.io/apimachinery/pkg/util/validation/field"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	paramsPath      = "spec.features[widget].parameters"
	refTenantName   = "tenant.name"
	refPlanReplicas = "plan.replicas"
	pathABC         = "a.b.c"
)

func widgetParamsPath() *field.Path {
	return field.NewPath("spec", "features").Key(widget).Child("parameters")
}

func typedBlueprint() *tlmv1alpha1.ServiceBlueprint {
	b := &tlmv1alpha1.ServiceBlueprint{}
	b.Name = widget
	b.Spec.Parameters = map[string]tlmv1alpha1.ParameterSpec{
		"count": {Type: tlmv1alpha1.ParameterTypeInteger, Minimum: new(int64(2)), Maximum: new(int64(1000))},
		"flag":  {Type: tlmv1alpha1.ParameterTypeBoolean},
		"label": {Type: tlmv1alpha1.ParameterTypeString},
		"ratio": {Type: tlmv1alpha1.ParameterTypeNumber, Minimum: new(int64(0)), Maximum: new(int64(1))},
		"width": {Type: tlmv1alpha1.ParameterTypeInteger},
		"scale": {Type: tlmv1alpha1.ParameterTypeNumber},
	}
	return b
}

func errorStrings(errs field.ErrorList) []string {
	if len(errs) == 0 {
		return nil
	}
	out := make([]string, 0, len(errs))
	for _, e := range errs {
		out = append(out, e.Error())
	}
	return out
}

func TestCheckParameters(t *testing.T) {
	bare := &tlmv1alpha1.ServiceBlueprint{}
	bare.Name = widget
	p := func(name string) string { return paramsPath + "." + name + ": Invalid value: " }

	tests := []struct {
		name   string
		bp     *tlmv1alpha1.ServiceBlueprint
		params string // "-" means a nil *JSON
		want   []string
	}{
		{"nil params", typedBlueprint(), "-", nil},
		{"empty raw", typedBlueprint(), "", nil},
		{"empty object", typedBlueprint(), `{}`, nil},
		{"empty object on blueprint without parameters", bare, `{}`, nil},
		{"nil params on blueprint without parameters", bare, "-", nil},
		{"params on blueprint without parameters", bare, `{"width": 1}`,
			[]string{paramsPath + ": Forbidden: ServiceBlueprint widget declares no parameters"}},
		{"unknown name", typedBlueprint(), `{"colour": 1}`,
			[]string{paramsPath + `.colour: Unsupported value: "colour": supported values: "count", "flag", "label", "ratio", "scale", "width"`}},
		{"not an object", typedBlueprint(), `[1]`, []string{paramsPath + ": Invalid value: [1]: must be an object"}},
		{"not JSON", typedBlueprint(), `{`, []string{paramsPath + ": Invalid value: must be a JSON object"}},
		{"null", typedBlueprint(), `{"width": null}`, []string{p("width") + "null: must not be null"}},

		{"integer 2", typedBlueprint(), `{"count": 2}`, nil},
		{"integer 500", typedBlueprint(), `{"count": 500}`, nil},
		{"integer 50.0", typedBlueprint(), `{"count": 50.0}`, nil},
		{"integer max", typedBlueprint(), `{"count": 1000}`, nil},
		{"integer 2.5", typedBlueprint(), `{"width": 2.5}`, []string{p("width") + "2.5: must be an integer"}},
		{"integer string", typedBlueprint(), `{"width": "50"}`, []string{p("width") + `"50": must be an integer`}},
		{"integer bool", typedBlueprint(), `{"width": true}`, []string{p("width") + "true: must be an integer"}},
		{"integer 1e20", typedBlueprint(), `{"width": 1e20}`, []string{p("width") + "1e+20: must be an integer"}},
		{"integer below minimum", typedBlueprint(), `{"count": 1}`,
			[]string{p("count") + "1: must be greater than or equal to 2"}},
		{"integer above maximum", typedBlueprint(), `{"count": 1001}`,
			[]string{p("count") + "1001: must be less than or equal to 1000"}},

		{"number 0.5", typedBlueprint(), `{"ratio": 0.5}`, nil},
		{"number integer", typedBlueprint(), `{"ratio": 1, "scale": 42}`, nil},
		{"number bounds inclusive", typedBlueprint(), `{"ratio": 0}`, nil},
		{"number above maximum", typedBlueprint(), `{"ratio": 1.5}`, []string{p("ratio") + "1.5: must be less than or equal to 1"}},
		{"number below minimum", typedBlueprint(), `{"ratio": -1}`, []string{p("ratio") + "-1: must be greater than or equal to 0"}},
		{"number string", typedBlueprint(), `{"scale": "x"}`, []string{p("scale") + `"x": must be a number`}},

		{"string", typedBlueprint(), `{"label": "x"}`, nil},
		{"string denies number", typedBlueprint(), `{"label": 5}`, []string{p("label") + "5: must be a string"}},

		{"boolean true", typedBlueprint(), `{"flag": true}`, nil},
		{"boolean false", typedBlueprint(), `{"flag": false}`, nil},
		{"boolean denies string", typedBlueprint(), `{"flag": "true"}`, []string{p("flag") + `"true": must be a boolean`}},

		{"several violations sorted by name", typedBlueprint(),
			`{"width": 1.5, "zz": 1, "label": 5, "flag": 1, "count": 2000}`,
			[]string{
				p("count") + "2000: must be less than or equal to 1000",
				p("flag") + "1: must be a boolean",
				p("label") + "5: must be a string",
				p("width") + "1.5: must be an integer",
				paramsPath + `.zz: Unsupported value: "zz": supported values: "count", "flag", "label", "ratio", "scale", "width"`,
			}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			params := rawParams(tt.params)
			if tt.params == "-" {
				params = nil
			}
			got := errorStrings(CheckParameters(widgetParamsPath(), tt.bp, params))
			NewWithT(t).Expect(got).To(Equal(tt.want))
		})
	}
}

func TestCheckValue(t *testing.T) {
	path := widgetParamsPath().Child("v")
	prefix := paramsPath + ".v: Invalid value: "
	intSpec := tlmv1alpha1.ParameterSpec{Type: tlmv1alpha1.ParameterTypeInteger, Minimum: new(int64(2)), Maximum: new(int64(1000))}
	numSpec := tlmv1alpha1.ParameterSpec{Type: tlmv1alpha1.ParameterTypeNumber, Minimum: new(int64(0)), Maximum: new(int64(1))}
	strSpec := tlmv1alpha1.ParameterSpec{Type: tlmv1alpha1.ParameterTypeString}
	boolSpec := tlmv1alpha1.ParameterSpec{Type: tlmv1alpha1.ParameterTypeBoolean}

	tests := []struct {
		name string
		spec tlmv1alpha1.ParameterSpec
		v    any
		want []string
	}{
		{"null", strSpec, nil, []string{prefix + "null: must not be null"}},
		{"int64", intSpec, int64(500), nil},
		{"whole float64", intSpec, float64(50), nil},
		{"fractional float64", intSpec, 2.5, []string{prefix + "2.5: must be an integer"}},
		{"float64 2^63", intSpec, 9223372036854775808.0, []string{prefix + "9.223372036854776e+18: must be an integer"}},
		{"int below minimum", intSpec, int64(1), []string{prefix + "1: must be greater than or equal to 2"}},
		{"whole float above maximum", intSpec, float64(1001), []string{prefix + "1001: must be less than or equal to 1000"}},
		{"number float", numSpec, 0.5, nil},
		{"number int", numSpec, int64(1), nil},
		{"number above maximum", numSpec, 1.5, []string{prefix + "1.5: must be less than or equal to 1"}},
		{"number below minimum", numSpec, int64(-1), []string{prefix + "-1: must be greater than or equal to 0"}},
		{"number string", numSpec, "0.5", []string{prefix + `"0.5": must be a number`}},
		{"string", strSpec, "x", nil},
		{"string denies int", strSpec, int64(5), []string{prefix + "5: must be a string"}},
		{"boolean", boolSpec, true, nil},
		{"boolean denies string", boolSpec, "true", []string{prefix + `"true": must be a boolean`}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(errorStrings(CheckValue(path, tt.spec, tt.v))).To(Equal(tt.want))
		})
	}
}

func TestParseReference(t *testing.T) {
	tests := []struct {
		ref  string
		want Reference
	}{
		{refTenantName, Reference{Kind: RefTenantName}},
		{refPlanReplicas, Reference{Kind: RefPlan, Key: "replicas"}},
		{"features.x.enabled", Reference{Kind: RefFeatureEnabled, Feature: "x"}},
		{"features.x.parameters.p", Reference{Kind: RefFeatureParameter, Feature: "x", Parameter: "p"}},
	}
	for _, tt := range tests {
		t.Run(tt.ref, func(t *testing.T) {
			g := NewWithT(t)
			got, err := ParseReference(tt.ref)
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(got).To(Equal(tt.want))
		})
	}

	for _, ref := range []string{
		"tenant.subdomain", "plan.", "plan.a.b", "features.x", "features.x.params.p",
		"features..enabled", "features.x.parameters.",
	} {
		t.Run(ref, func(t *testing.T) {
			g := NewWithT(t)
			got, err := ParseReference(ref)
			g.Expect(err).To(MatchError(`unknown reference "` + ref + `"`))
			g.Expect(got).To(Equal(Reference{}))
		})
	}
}

func TestIsReference(t *testing.T) {
	tests := []struct {
		v    string
		want bool
	}{
		{refTenantName, true},
		{refPlanReplicas, true},
		{"features.x.enabled", true},
		{"tenant.", true},
		{"widget-token", false},
		{"tenant", false},
		{"plane", false},
		{"features", false},
		{"", false},
	}
	for _, tt := range tests {
		t.Run(tt.v, func(t *testing.T) {
			NewWithT(t).Expect(IsReference(tt.v)).To(Equal(tt.want))
		})
	}
}

func TestKeyCollision(t *testing.T) {
	tests := []struct {
		name      string
		key       string
		written   []string
		wantOther string
		wantBad   bool
	}{
		{"nothing written", pathAB, nil, "", false},
		{"equal keys", pathAB, []string{"c", pathAB}, pathAB, true},
		{"key into an earlier key", pathABC, []string{pathAB}, pathAB, true},
		{"earlier key into key", "a", []string{pathAB}, pathAB, true},
		{"shared prefix is not a collision", "auto", []string{"autoscaling", "autoscaling.min"}, "", false},
		{"longer sibling is not a collision", "autoscaling", []string{"auto"}, "", false},
		{"sibling paths", "a.c", []string{pathAB}, "", false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			other, bad := KeyCollision(tt.key, tt.written)
			g.Expect(bad).To(Equal(tt.wantBad))
			g.Expect(other).To(Equal(tt.wantOther))
		})
	}
}

func TestDecodeJSON(t *testing.T) {
	tests := []struct {
		raw     string
		want    any
		wantErr bool
	}{
		{`50`, int64(50), false},
		{`50.0`, float64(50), false},
		{`2.5`, 2.5, false},
		{`{"n": 1, "l": [true, "s", null]}`, map[string]any{"n": int64(1), "l": []any{true, "s", nil}}, false},
		{`{`, nil, true},
	}
	for _, tt := range tests {
		t.Run(tt.raw, func(t *testing.T) {
			g := NewWithT(t)
			got, err := DecodeJSON([]byte(tt.raw))
			if tt.wantErr {
				g.Expect(err).To(HaveOccurred())
				return
			}
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(got).To(Equal(tt.want))
		})
	}
}
