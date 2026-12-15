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
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/blueprint"
)

// testCatalog has made-up blueprints that cover every rule: alpha is optOut on both plans, beta is
// optIn and subscription only, premium is optOut and subscription only, gated needs a label, widget declares parameters, and needy, picky and
// premium depend on others.
func testCatalog() map[string]*tlmv1alpha1.ServiceBlueprint {
	both := []tlmv1alpha1.Plan{free, sub}
	return catalogOf(
		newBP(nAlpha, optOut, both),
		newBP(nBeta, optIn, []tlmv1alpha1.Plan{sub}),
		newBP("premium", optOut, []tlmv1alpha1.Plan{sub}),
		newBP(nGated, optOut, both, selectLabel(keyTier, valGold)),
		newBP(nWidget, optIn, both, params(map[string]tlmv1alpha1.ParameterSpec{
			"count": {Type: tlmv1alpha1.ParameterTypeInteger, Minimum: new(int64(2)), Maximum: new(int64(10))},
			"label": {Type: tlmv1alpha1.ParameterTypeString},
		})),
		newBP("needy", optOut, both, deps(nAlpha)),
		newBP("needier", optOut, both, deps(nAlpha, "ghost")),
	)
}

func tenant(plan tlmv1alpha1.Plan, features map[string]tlmv1alpha1.FeatureSpec, labels map[string]string) *tlmv1alpha1.Tenant {
	return &tlmv1alpha1.Tenant{
		ObjectMeta: metav1.ObjectMeta{Name: "acme", Labels: labels},
		Spec: tlmv1alpha1.TenantSpec{
			DisplayName: "Acme", Subdomain: "acme", Plan: plan, Features: features,
			Admin: tlmv1alpha1.TenantAdmin{FirstName: "Ada", LastName: "Example", Email: "admin@example.com"},
		},
	}
}

var gold = map[string]string{keyTier: valGold}

func on() tlmv1alpha1.FeatureSpec  { return tlmv1alpha1.FeatureSpec{Enabled: new(true)} }
func off() tlmv1alpha1.FeatureSpec { return tlmv1alpha1.FeatureSpec{Enabled: new(false)} }

type features = map[string]tlmv1alpha1.FeatureSpec

func TestValidateTenant(t *testing.T) {
	tests := []struct {
		name   string
		tenant *tlmv1alpha1.Tenant
		want   []string
	}{
		{"a valid Tenant", tenant(free, nil, gold), nil},
		{"T-feature-unknown", tenant(free, features{"chat-bots": on(), "crossTenantCommunication": {}, "Alpha": on()}, gold), []string{
			`spec.features[Alpha]: Invalid value: "Alpha": no ServiceBlueprint has this name`,
			`spec.features[chat-bots]: Invalid value: "chat-bots": no ServiceBlueprint has this name`,
			`spec.features[crossTenantCommunication]: Invalid value: "crossTenantCommunication": no ServiceBlueprint has this name`,
		}},
		{"T-feature-plan with enabled true", tenant(free, features{nBeta: on()}, gold), []string{
			`spec.features[beta].enabled: Forbidden: ServiceBlueprint beta is not available on plan free (eligible plans: subscription)`,
		}},
		{"T-feature-plan accepts enabled false", tenant(free, features{nBeta: off()}, gold), nil},
		{"T-feature-plan accepts an eligible plan", tenant(sub, features{nBeta: on()}, gold), nil},
		{"T-feature-plan on an optOut key without enabled", tenant(free, features{"premium": {}}, gold), []string{
			`spec.features[premium]: Forbidden: ServiceBlueprint premium is not available on plan free (eligible plans: subscription)`,
		}},
		{"T-feature-selector on an optOut key without enabled", tenant(free, features{nGated: {}}, nil), []string{
			`spec.features[gated]: Forbidden: ServiceBlueprint gated applies only to Tenants whose labels match tier=gold`,
		}},
		{"T-feature-selector with enabled true", tenant(free, features{nGated: on()}, nil), []string{
			`spec.features[gated].enabled: Forbidden: ServiceBlueprint gated applies only to Tenants whose labels match tier=gold`,
		}},
		{"T-feature-selector accepts the label", tenant(free, features{nGated: on()}, gold), nil},
		{"T-feature-selector accepts enabled false", tenant(free, features{nGated: off()}, nil), nil},
		{"T-param on a disabled feature", tenant(free, features{nWidget: {Enabled: new(false), Parameters: raw(`{"count":1}`)}}, gold), []string{
			`spec.features[widget].parameters.count: Invalid value: 1: must be greater than or equal to 2`,
		}},
		{"T-param accepts omitted parameters", tenant(free, features{nWidget: on()}, gold), nil},
		{"T-param-none", tenant(free, features{nAlpha: {Parameters: raw(`{"x":1}`)}}, gold), []string{
			`spec.features[alpha].parameters: Forbidden: ServiceBlueprint alpha declares no parameters`,
		}},
		{"T-param-unknown", tenant(free, features{nWidget: {Parameters: raw(`{"cuont":3}`)}}, gold), []string{
			`spec.features[widget].parameters.cuont: Unsupported value: "cuont": supported values: "count", "label"`,
		}},
		{"T-param-null and T-param-type", tenant(free, features{nWidget: {Parameters: raw(`{"count":"5","label":null}`)}}, gold), []string{
			`spec.features[widget].parameters.label: Invalid value: null: must not be null`,
			`spec.features[widget].parameters.count: Invalid value: "5": must be an integer`,
		}},
		{"T-param-max", tenant(free, features{nWidget: {Parameters: raw(`{"count":11}`)}}, gold), []string{
			`spec.features[widget].parameters.count: Invalid value: 11: must be less than or equal to 10`,
		}},
		{"T-dependency Disabled names every applicable dependent", tenant(free, features{nAlpha: off()}, gold), []string{
			`spec.features[alpha].enabled: Forbidden: alpha is required by needier, needy, which apply to this Tenant (ADR 0001 decision 4)`,
		}},
		{"T-dependency accepts disabling the dependents too", tenant(free, features{nAlpha: off(), "needy": off(), "needier": off()}, gold), nil},
		{"T-dependency ignores a dependency that isn't registered", tenant(free, nil, gold), nil},
		{"several rules in one request, in rule order", tenant(free, features{"nope": on(), nBeta: on(), nAlpha: off()}, gold), []string{
			`spec.features[nope]: Invalid value: "nope": no ServiceBlueprint has this name`,
			`spec.features[beta].enabled: Forbidden: ServiceBlueprint beta is not available on plan free (eligible plans: subscription)`,
			`spec.features[alpha].enabled: Forbidden: alpha is required by needier, needy, which apply to this Tenant (ADR 0001 decision 4)`,
		}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			expectViolations(t, ValidateTenant(tt.tenant, testCatalog()), tt.want)
		})
	}
}

// The causes beyond decision 4's Disabled: each would leave the dependent DependencyNotApplicable.
func TestValidateTenant_DependencyCauses(t *testing.T) {
	both := []tlmv1alpha1.Plan{free, sub}
	tests := []struct {
		name    string
		catalog map[string]*tlmv1alpha1.ServiceBlueprint
		tenant  *tlmv1alpha1.Tenant
		want    []string
	}{
		{"NotEnabled",
			catalogOf(newBP(nAlpha, optIn, both), newBP("needy", optOut, both, deps(nAlpha))),
			tenant(free, nil, nil),
			[]string{`spec.features[alpha].enabled: Required value: alpha is optIn and is required by needy, which applies to this Tenant; enable alpha or disable needy`}},
		{"PlanIneligible after a plan change",
			catalogOf(newBP(nAlpha, optOut, []tlmv1alpha1.Plan{sub}), newBP("needy", optOut, both, deps(nAlpha))),
			tenant(free, nil, nil),
			[]string{`spec.plan: Invalid value: "free": alpha is not available on plan free and is required by needy, which applies to this Tenant`}},
		{"a dependent that applies only on another plan",
			catalogOf(newBP(nAlpha, optOut, both), newBP("needy", optOut, []tlmv1alpha1.Plan{sub}, deps(nAlpha))),
			tenant(free, features{nAlpha: off()}, nil),
			nil},
		{"the same dependent after the plan change that makes it apply",
			catalogOf(newBP(nAlpha, optOut, both), newBP("needy", optOut, []tlmv1alpha1.Plan{sub}, deps(nAlpha))),
			tenant(sub, features{nAlpha: off()}, nil),
			[]string{`spec.features[alpha].enabled: Forbidden: alpha is required by needy, which applies to this Tenant (ADR 0001 decision 4)`}},
		{"SelectorMismatch",
			catalogOf(newBP(nAlpha, optOut, both, selectLabel(keyTier, valGold)), newBP("needy", optOut, both, deps(nAlpha))),
			tenant(free, nil, nil),
			[]string{`metadata.labels: Forbidden: alpha applies only to Tenants whose labels match tier=gold and is required by needy, which applies to this Tenant`}},
		{"a label that makes a dependent apply",
			catalogOf(newBP(nAlpha, optOut, both), newBP("needy", optOut, both, deps(nAlpha), selectLabel(keyTier, valGold))),
			tenant(free, features{nAlpha: off()}, gold),
			[]string{`spec.features[alpha].enabled: Forbidden: alpha is required by needy, which applies to this Tenant (ADR 0001 decision 4)`}},
		{"a dependent with an invalid selector is the catalog's fault",
			catalogOf(newBP(nAlpha, optOut, both), newBP("needy", optOut, both, deps(nAlpha), func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{{Key: "a", Operator: "Bad"}}}
			})),
			tenant(free, features{nAlpha: off()}, nil),
			nil},
		{"a cycle pair is accepted",
			catalogOf(newBP(nAlpha, optOut, both, deps(nBeta)), newBP(nBeta, optOut, both, deps(nAlpha))),
			tenant(free, nil, nil),
			nil},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			expectViolations(t, ValidateTenant(tt.tenant, tt.catalog), tt.want)
		})
	}
}

func TestValidateTenant_Email(t *testing.T) {
	tests := []struct {
		email string
		valid bool
	}{
		{"admin@example.com", true},
		{"first.last+ops@mail.example.com", true},
		{"Admin@Example.COM", true},
		{"admin@example..com", false},
		{".admin@example.com", false},
		{"admin.@example.com", false},
		{"a..b@example.com", false},
		{"Name <a@example.com>", false},
		{`"a b"@example.com`, false},
		{`"ab"@example.com`, false},
		{"a@-x.example.com", false},
		{"a@[1.2.3.4]", false},
		{"a@example_x.com", false},
	}
	const msg = "spec.admin.email: Invalid value: must be a plain address local@domain, where local is a dot-atom and domain is a DNS name"
	for _, tt := range tests {
		t.Run(tt.email, func(t *testing.T) {
			tn := tenant(free, nil, nil)
			tn.Spec.Admin.Email = tt.email
			var want []string
			if !tt.valid {
				want = []string{msg}
			}
			got := ValidateTenant(tn, nil)
			expectViolations(t, got, want)
			if len(got) > 0 && got[0].Rule != RuleTenantEmail {
				t.Errorf("rule = %s", got[0].Rule)
			}
		})
	}
}

func TestValidateTenant_RuleIDs(t *testing.T) {
	tn := tenant(free, features{
		"nope":  on(),
		nBeta:   on(),
		nGated:  on(),
		nAlpha:  {Enabled: new(false), Parameters: raw(`{"x":1}`)},
		nWidget: {Parameters: raw(`{"count":0,"label":5,"other":true,"zz":null}`)},
	}, nil)
	tn.Spec.Admin.Email = "bad@@example.com"
	got := ValidateTenant(tn, testCatalog()).Rules()
	want := []string{RuleTenantEmail, RuleTenantFeatureUnknown, RuleTenantFeaturePlan, RuleTenantFeatureSelector,
		RuleTenantParamNone, RuleTenantParamUnknown, RuleTenantParamType, RuleTenantParamMin, RuleTenantDependency}
	if !slices.Equal(got, want) {
		t.Errorf("rules:\n got  %v\n want %v", got, want)
	}
}

func TestRatchet(t *testing.T) {
	cat := testCatalog()
	broken := func(count string) *tlmv1alpha1.Tenant {
		return tenant(free, features{nWidget: {Parameters: raw(`{"count":` + count + `}`)}}, gold)
	}
	tests := []struct {
		name     string
		old, new *tlmv1alpha1.Tenant
		want     []string
	}{
		{"an unchanged violation is dropped", broken("11"), withDisplayName(broken("11")), nil},
		{"a changed value is kept", broken("11"), broken("12"),
			[]string{`spec.features[widget].parameters.count: Invalid value: 12: must be less than or equal to 10`}},
		{"a fix passes", broken("11"), broken("5"), nil},
		{"a new violation next to an old one is kept", broken("11"), withFeature(broken("11"), "nope"),
			[]string{`spec.features[nope]: Invalid value: "nope": no ServiceBlueprint has this name`}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			expectViolations(t, Ratchet(ValidateTenant(tt.new, cat), ValidateTenant(tt.old, cat)), tt.want)
		})
	}
}

func withDisplayName(t *tlmv1alpha1.Tenant) *tlmv1alpha1.Tenant {
	t.Spec.DisplayName = "Renamed"
	return t
}

func withFeature(t *tlmv1alpha1.Tenant, key string) *tlmv1alpha1.Tenant {
	t.Spec.Features[key] = on()
	return t
}

// Every origin blueprint.CheckParameters can set has a rule, so no denial goes unlabelled.
func TestParamRulesCoverEveryOrigin(t *testing.T) {
	for _, origin := range blueprint.ParameterOrigins {
		if paramRules[origin] == "" {
			t.Errorf("origin %q has no rule ID", origin)
		}
	}
	if len(paramRules) != len(blueprint.ParameterOrigins) {
		t.Errorf("paramRules has %d entries for %d origins", len(paramRules), len(blueprint.ParameterOrigins))
	}
}
