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

package admission

import (
	"slices"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

var testPlans = config.Plans{
	free: {"replicas": int64(1)},
	sub:  {"replicas": int64(2), "burst": true},
}

func path(p string, t tlmv1alpha1.IngressPathType) tlmv1alpha1.IngressPath {
	return tlmv1alpha1.IngressPath{Path: p, PathType: t, ServicePort: 8080}
}

func widgetBP(opts ...bpOpt) *tlmv1alpha1.ServiceBlueprint {
	return newBP(nWidget, optIn, []tlmv1alpha1.Plan{free, sub}, opts...)
}

func intParam(def string, minimum, maximum *int64) tlmv1alpha1.ParameterSpec {
	p := tlmv1alpha1.ParameterSpec{Type: tlmv1alpha1.ParameterTypeInteger, Minimum: minimum, Maximum: maximum}
	if def != "" {
		p.Default = raw(def)
	}
	return p
}

func TestValidateBlueprint(t *testing.T) {
	const (
		exact  = tlmv1alpha1.IngressPathTypeExact
		prefix = tlmv1alpha1.IngressPathTypePathPrefix
		regex  = tlmv1alpha1.IngressPathTypeRegularExpression
	)
	tests := []struct {
		name string
		bp   *tlmv1alpha1.ServiceBlueprint
		want []string
	}{
		{"a valid blueprint", widgetBP(
			params(map[string]tlmv1alpha1.ParameterSpec{nMaxConn: intParam("100", new(int64(1)), new(int64(1000)))}),
			mapping(map[string]string{
				"replicaCount": refPlanReplicas,
				"name":         "tenant.name",
				nMaxConn:       "features.widget.parameters.maxConnections",
				"alphaOn":      "features.alpha.enabled",
				"auth.secret":  "widget-token",
			}),
			ingress(path("/widget", prefix), path("/api/v1", exact), path(`^/ws/[a-z]+$`, regex)),
		), nil},
		{"B-selector", widgetBP(func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{{Key: keyTier, Operator: "In"}}}
		}), []string{
			`spec.eligibility.tenantSelector: Invalid value: "{\"matchExpressions\":[{\"key\":\"tier\",\"operator\":\"In\"}]}": ` +
				`invalid tenantSelector: values: Invalid value: null: for 'in', 'notin' operators, values set can't be empty`,
		}},
		{"B-vm-key", widgetBP(mapping(map[string]string{"a..b": "x", ".a": "x", "a b": "x"})), []string{
			`spec.valueMapping[.a]: Invalid value: ".a": must be dot-separated names with no empty segment`,
			`spec.valueMapping[a b]: Invalid value: "a b": must be dot-separated names with no empty segment`,
			`spec.valueMapping[a..b]: Invalid value: "a..b": must be dot-separated names with no empty segment`,
		}},
		{"B-vm-collision", widgetBP(mapping(map[string]string{"autoscaling": refPlanReplicas, "autoscaling.enabled": "plan.burst"})), []string{
			`spec.valueMapping[autoscaling.enabled]: Invalid value: "autoscaling.enabled": collides with key "autoscaling"`,
		}},
		{"B-vm-ref", widgetBP(mapping(map[string]string{
			"a": "tenant.subdomain",
			"b": "plan.",
			"c": "features.widget",
			"d": "features.widget.params.maxConnections",
			"e": "features.Alpha.enabled",
			"f": "features.alpha-2.enabled",
		})), []string{
			`spec.valueMapping[a]: Invalid value: "tenant.subdomain": unknown reference "tenant.subdomain"`,
			`spec.valueMapping[b]: Invalid value: "plan.": unknown reference "plan."`,
			`spec.valueMapping[c]: Invalid value: "features.widget": unknown reference "features.widget"`,
			`spec.valueMapping[d]: Invalid value: "features.widget.params.maxConnections": unknown reference "features.widget.params.maxConnections"`,
			`spec.valueMapping[e]: Invalid value: "features.Alpha.enabled": Alpha is not a ServiceBlueprint name (ADR 0001 decision 41)`,
			`spec.valueMapping[f]: Invalid value: "features.alpha-2.enabled": alpha-2 is not a ServiceBlueprint name (ADR 0001 decision 41)`,
		}},
		{"B-vm-own-param", widgetBP(
			params(map[string]tlmv1alpha1.ParameterSpec{nMaxConn: intParam("100", nil, nil)}),
			mapping(map[string]string{"m": "features.widget.parameters.maxConection"}),
		), []string{
			`spec.valueMapping[m]: Invalid value: "features.widget.parameters.maxConection": parameter maxConection is not declared in spec.parameters`,
		}},
		{"B-param-default-needed", widgetBP(
			params(map[string]tlmv1alpha1.ParameterSpec{nMaxConn: intParam("", nil, nil), "unused": intParam("", nil, nil)}),
			mapping(map[string]string{"m": "features.widget.parameters.maxConnections"}),
		), []string{
			`spec.parameters[maxConnections].default: Required value: valueMapping references this parameter, so Tenants that omit it need a default`,
		}},
		{"B-param-default", widgetBP(params(map[string]tlmv1alpha1.ParameterSpec{
			"a": intParam(`"50"`, nil, nil),
			"b": intParam("0", new(int64(1)), new(int64(1000))),
			"c": intParam("1001", new(int64(1)), new(int64(1000))),
			"d": intParam("null", nil, nil),
			"e": {Type: tlmv1alpha1.ParameterTypeBoolean, Default: raw(`"true"`)},
			"f": intParam("50.0", nil, nil),
		})), []string{
			`spec.parameters[a].default: Invalid value: "50": must be an integer`,
			`spec.parameters[b].default: Invalid value: 0: must be greater than or equal to 1`,
			`spec.parameters[c].default: Invalid value: 1001: must be less than or equal to 1000`,
			`spec.parameters[d].default: Invalid value: null: must not be null`,
			`spec.parameters[e].default: Invalid value: "true": must be a boolean`,
		}},
		{"B-path", widgetBP(ingress(
			path("/a//b", prefix), path("/a/./b", exact), path("/a/../b", prefix), path("/a/..", prefix), path("/a/.", exact),
			path("/a%2Fb", prefix), path("/a%2fb", prefix), path("/a#b", exact), path("/a b", prefix),
			path("/.well-known", prefix), path("/a..b", exact),
		)), []string{
			`spec.ingress[/a b].path: Invalid value: "/a b": must not contain whitespace`,
			`spec.ingress[/a#b].path: Invalid value: "/a#b": must not contain #`,
			`spec.ingress[/a%2Fb].path: Invalid value: "/a%2Fb": must not contain an encoded slash (%2f or %2F)`,
			`spec.ingress[/a%2fb].path: Invalid value: "/a%2fb": must not contain an encoded slash (%2f or %2F)`,
			`spec.ingress[/a/../b].path: Invalid value: "/a/../b": must not contain a . or .. segment`,
			`spec.ingress[/a/..].path: Invalid value: "/a/..": must not contain a . or .. segment`,
			`spec.ingress[/a/./b].path: Invalid value: "/a/./b": must not contain a . or .. segment`,
			`spec.ingress[/a/.].path: Invalid value: "/a/.": must not contain a . or .. segment`,
			`spec.ingress[/a//b].path: Invalid value: "/a//b": must not contain //`,
		}},
		{"B-path reports every problem of one path", widgetBP(ingress(path("//a/./b#", prefix))), []string{
			`spec.ingress[//a/./b#].path: Invalid value: "//a/./b#": must not contain //; must not contain a . or .. segment; must not contain #`,
		}},
		{"B-path-regex", widgetBP(ingress(path("/a(b", regex), path("/a//b", regex))), []string{
			`spec.ingress[/a(b].path: Invalid value: "/a(b": not a valid RE2 expression: error parsing regexp: missing closing ): ` + "`/a(b`",
		}},
	}
	cat := catalogOf(newBP(nAlpha, optOut, []tlmv1alpha1.Plan{free}))
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			vs, warnings := ValidateBlueprint(tt.bp, testPlans, cat)
			expectViolations(t, vs, tt.want)
			if len(warnings) > 0 {
				t.Errorf("unexpected warnings %q", warnings)
			}
		})
	}
}

func TestValidateBlueprint_Warnings(t *testing.T) {
	bp := widgetBP(mapping(map[string]string{
		"a": refPlanReplicas,
		"b": "plan.postgresInstances",
		"c": "features.ghost.enabled",
		"d": "features.alpha.enabled",
	}))
	vs, warnings := ValidateBlueprint(bp, testPlans, catalogOf(newBP(nAlpha, optOut, []tlmv1alpha1.Plan{free})))
	expectViolations(t, vs, nil)
	want := []string{
		"valueMapping[b]: plan key postgresInstances is not in the tenant operator's plan table; Tenants get ValueMappingFailed until it is added",
		"valueMapping[c]: features.ghost names no registered ServiceBlueprint",
	}
	if !slices.Equal([]string(warnings), want) {
		t.Errorf("warnings:\n got  %q\n want %q", warnings, want)
	}
}

func TestValidateBlueprint_RuleIDs(t *testing.T) {
	bp := widgetBP(
		params(map[string]tlmv1alpha1.ParameterSpec{"p": intParam("", nil, nil), "q": intParam(`"x"`, nil, nil)}),
		mapping(map[string]string{"k..": "x", "a": refPlanReplicas, "a.b": "tenant.nope", "c": "features.widget.parameters.p", "d": "features.widget.parameters.z"}),
		ingress(path("/a//b", tlmv1alpha1.IngressPathTypeExact), path("(", tlmv1alpha1.IngressPathTypeRegularExpression)),
		func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchLabels: map[string]string{"bad key!": "x"}}
		},
	)
	vs, _ := ValidateBlueprint(bp, testPlans, nil)
	want := []string{RuleBlueprintSelector, RuleBlueprintValueMappingKey, RuleBlueprintValueMappingClash, RuleBlueprintValueMappingRef,
		RuleBlueprintValueMappingParam, RuleBlueprintParamDefaultNeeded, RuleBlueprintParamDefault, RuleBlueprintPath, RuleBlueprintPathRegex}
	if got := vs.Rules(); !slices.Equal(got, want) {
		t.Errorf("rules:\n got  %v\n want %v", got, want)
	}
}

// Every name decision 41 accepts passes the feature-name check in features.<x> references, and the
// pattern is the CRD's (api/v1alpha1 tests compare the CRD rule with the same string).
func TestBlueprintNamePattern(t *testing.T) {
	if blueprintName.String() != `^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$` {
		t.Fatalf("pattern drifted from ADR 0001 decision 41: %s", blueprintName)
	}
}
